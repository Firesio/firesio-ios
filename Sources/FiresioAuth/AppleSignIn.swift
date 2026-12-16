import CryptoKit
import FiresioCore
import Foundation
import Security
#if canImport(AuthenticationServices)
import AuthenticationServices
#endif
#if os(iOS)
import UIKit
#endif

/// The nonce of one Sign in with Apple attempt: `hashed` goes into Apple's request
/// (`ASAuthorizationAppleIDRequest.nonce`, so Apple puts it in the identity token) and `raw` goes to
/// the server, which checks that the token's nonce is its SHA-256. Make a new one per attempt.
public struct AppleNonce: Sendable, Equatable {
    /// The random value sent to the server.
    public let raw: String
    /// The lowercase hex SHA-256 of `raw`, given to Apple.
    public let hashed: String

    /// A nonce from a known raw value (tests).
    public init(raw: String) {
        self.raw = raw
        hashed = Self.sha256Hex(raw)
    }

    /// A new nonce of 32 random bytes from the system's secure generator, as base64url.
    public static func make() -> AppleNonce {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            bytes = Array(SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })
        }
        let raw = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return AppleNonce(raw: raw)
    }

    /// The lowercase hex SHA-256 of a text's UTF-8 bytes.
    public static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

#if canImport(AuthenticationServices)
public extension AppleIDCredential {
    /// Everything Apple's credential gives that the server keeps; `nil` when it carries no identity token.
    init?(_ credential: ASAuthorizationAppleIDCredential) {
        guard let data = credential.identityToken, let token = String(data: data, encoding: .utf8), !token.isEmpty else {
            return nil
        }
        let name = credential.fullName.map { PersonNameComponentsFormatter().string(from: $0) }?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(
            identityToken: token,
            authorizationCode: credential.authorizationCode.flatMap { String(data: $0, encoding: .utf8) },
            displayName: (name?.isEmpty ?? true) ? nil : name,
            givenName: Self.nonEmpty(credential.fullName?.givenName),
            familyName: Self.nonEmpty(credential.fullName?.familyName),
            email: Self.nonEmpty(credential.email),
            realUserStatus: credential.realUserStatus.rawValue,
            userID: Self.nonEmpty(credential.user)
        )
    }

    private static func nonEmpty(_ text: String?) -> String? {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty ?? true) ? nil : trimmed
    }
}

public extension AppleNonce {
    /// Puts this nonce's hash into Apple's request (for `SignInWithAppleButton`'s `onRequest`).
    func apply(to request: ASAuthorizationAppleIDRequest) {
        request.nonce = hashed
    }
}
#endif

/// Where `AuthSession` asks Apple whether the Apple ID the device signed in with is still valid, and
/// hears that the person revoked it. A protocol so tests fake Apple.
public protocol AppleCredentialSource: Sendable {
    /// `ASAuthorizationAppleIDProvider.getCredentialState(forUserID:)`; `.unknown` when Apple cannot say.
    func state(forUserID userID: String) async -> AppleCredentialState
    /// One element each time Apple posts `credentialRevokedNotification`; ends when the stream is dropped.
    func revocations() -> AsyncStream<Void>
}

/// Apple's own answers (`ASAuthorizationAppleIDProvider`).
public struct SystemAppleCredentialSource: AppleCredentialSource {
    public init() {}

    public func state(forUserID userID: String) async -> AppleCredentialState {
        #if canImport(AuthenticationServices)
        do {
            switch try await ASAuthorizationAppleIDProvider().credentialState(forUserID: userID) {
            case .authorized: return .authorized
            case .revoked: return .revoked
            case .notFound: return .notFound
            case .transferred: return .transferred
            @unknown default: return .unknown
            }
        } catch {
            return .unknown
        }
        #else
        return .unknown
        #endif
    }

    public func revocations() -> AsyncStream<Void> {
        #if canImport(AuthenticationServices)
        AsyncStream { continuation in
            let task = Task {
                for await _ in NotificationCenter.default.notifications(named: ASAuthorizationAppleIDProvider.credentialRevokedNotification) {
                    continuation.yield()
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        #else
        AsyncStream { $0.finish() }
        #endif
    }
}

#if os(iOS)
/// Shows Apple's own sheet and returns what it gives, for apps that do not use
/// `SignInWithAppleButton`: a credential to sign in with, or the fresh one-time code that
/// `deleteAccount(appleAuthorizationCode:)` sends so the server revokes the Apple grant.
@MainActor
public final class AppleAuthorizationSheet: NSObject {
    private var pending: CheckedContinuation<ASAuthorization, any Error>?
    /// Held while the sheet is up: the controller does not keep itself.
    private var controller: ASAuthorizationController?
    private let anchor: (@MainActor () -> ASPresentationAnchor)?

    /// - Parameter anchor: the window the sheet is shown over. By default the application's key
    ///   window; an app extension has no application object, so it passes its own.
    public init(anchor: (@MainActor () -> ASPresentationAnchor)? = nil) {
        self.anchor = anchor
        super.init()
    }

    /// Asks Apple for a credential with `nonce` and `scopes` (the name and the address by default:
    /// Apple gives them only at the first sign-in, and the server keeps them).
    public func credential(nonce: AppleNonce, scopes: [ASAuthorization.Scope] = [.fullName, .email]) async throws(AuthError) -> AppleIDCredential {
        let request = ASAuthorizationAppleIDProvider().createRequest()
        request.requestedScopes = scopes
        nonce.apply(to: request)
        let authorization = try await perform(request)
        guard let apple = authorization.credential as? ASAuthorizationAppleIDCredential,
              let credential = AppleIDCredential(apple) else { throw .appleSignInFailed }
        return credential
    }

    /// Asks Apple again, with no scopes, for a fresh one-time authorization code; `nil` when the
    /// person cancels or Apple fails (the deletion goes ahead without it).
    public func authorizationCode() async -> String? {
        let request = ASAuthorizationAppleIDProvider().createRequest()
        request.requestedScopes = []
        guard let authorization = try? await perform(request),
              let apple = authorization.credential as? ASAuthorizationAppleIDCredential else { return nil }
        return apple.authorizationCode.flatMap { String(data: $0, encoding: .utf8) }
    }

    private func perform(_ request: ASAuthorizationAppleIDRequest) async throws(AuthError) -> ASAuthorization {
        guard pending == nil else { throw .appleSignInFailed }
        let controller = ASAuthorizationController(authorizationRequests: [request])
        controller.delegate = self
        controller.presentationContextProvider = self
        self.controller = controller
        do {
            return try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                controller.performRequests()
            }
        } catch let error as ASAuthorizationError where error.code == .canceled {
            throw .appleSignInCancelled
        } catch {
            throw .appleSignInFailed
        }
    }

    private func finish(_ result: Result<ASAuthorization, any Error>) {
        pending?.resume(with: result)
        pending = nil
        controller = nil
    }
}

extension AppleAuthorizationSheet: ASAuthorizationControllerDelegate {
    public nonisolated func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        MainActor.assumeIsolated { finish(.success(authorization)) }
    }

    public nonisolated func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: any Error) {
        MainActor.assumeIsolated { finish(.failure(error)) }
    }
}

extension AppleAuthorizationSheet: ASAuthorizationControllerPresentationContextProviding {
    public nonisolated func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            if let anchor { return anchor() }
            // Not `UIApplication.shared`: it does not compile into an app extension (FiresioApplication).
            let scenes = FiresioApplication.shared?.connectedScenes.compactMap { $0 as? UIWindowScene } ?? []
            let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
            if let window = scene?.keyWindow ?? scene?.windows.first { return window }
            return scene.map { UIWindow(windowScene: $0) } ?? ASPresentationAnchor()
        }
    }
}
#endif
