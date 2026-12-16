import FiresioCore
import Foundation

public extension AuthSession {
    /// Apple's stable user id of the Apple ID this device signed in with, kept with the session;
    /// `nil` before a Sign in with Apple (or when the credential gave no id).
    var appleUserID: String? {
        try? loadIfNeeded()
        return session?.appleUserID
    }

    /// What Apple last said about that Apple ID (`checkAppleCredential()`); `nil` before a check, or
    /// when there is no Apple ID. A state of `.unknown` (Apple could not say) never replaces it.
    var appleCredentialState: AppleCredentialState? { appleState }

    /// A new stream of each answer Apple gave about the Apple ID from now on (no replay; read
    /// `appleCredentialState`): `authorized`, or `revoked` and `notFound` when the person revoked the
    /// app's access in Settings or removed the Apple ID. The kit never signs the person out on its
    /// own: the app decides what to show (and whether to offer deleting the account).
    nonisolated func appleCredentialStates() -> AsyncStream<AppleCredentialState> {
        credentialBroadcaster.stream()
    }

    /// Asks Apple whether the Apple ID this device signed in with is still valid, at launch (`start()`
    /// does) and whenever Apple posts its revocation notification (also listened to once `start()`
    /// has run). `nil` when there is no Apple ID to ask about.
    @discardableResult
    func checkAppleCredential() async -> AppleCredentialState? {
        try? loadIfNeeded()
        guard let userID = session?.appleUserID else { return nil }
        let state = await options.appleCredentials.state(forUserID: userID)
        guard session?.appleUserID == userID else { return nil }
        guard state != .unknown else { return appleState }
        appleState = state
        if state.isRevoked {
            logger.notice("Apple says the Apple ID this account signed in with was revoked (\(state.rawValue, privacy: .public))")
        }
        credentialBroadcaster.publish(state)
        return state
    }
}

extension AuthSession {
    /// Listens (once) for Apple's revocation notification and checks the credential when it comes.
    func observeAppleRevocations() {
        guard revocationTask == nil else { return }
        let revocations = options.appleCredentials.revocations()
        revocationTask = Task { [weak self] in
            for await _ in revocations {
                guard let self else { return }
                await self.checkAppleCredential()
            }
        }
    }
}

extension AuthSession: SessionAccountSource {
    public func currentAccountID() async -> String? {
        currentAccount?.id
    }

    public nonisolated func accountIDChanges() -> AsyncStream<String?> {
        let events = events()
        return AsyncStream { continuation in
            let task = Task {
                for await event in events {
                    if case .accountChanged(let account) = event { continuation.yield(account?.id) }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
