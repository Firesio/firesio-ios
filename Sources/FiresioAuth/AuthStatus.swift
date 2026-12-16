import Foundation
import Observation

/// An `AuthSession`'s state for SwiftUI: observe it in a view, act through the session.
///
/// ```swift
/// @State private var status = AuthStatus(session: auth)
/// if status.isSessionLost { SignInAgainView() }
/// ```
@MainActor
@Observable
public final class AuthStatus {
    /// The stored session's account (also while lost); `nil` signed out.
    public private(set) var account: FiresioAccount?
    /// The server refused the session (`AuthEvent.sessionLost`).
    public private(set) var isSessionLost = false
    /// The last bootstrap failure, cleared when an account arrives.
    public private(set) var bootstrapError: AuthError?
    /// What Apple last said about the Apple ID the device signed in with; `isRevoked` means the
    /// person revoked the app's access (the app decides what to show). `nil` before a check or with no Apple ID.
    public private(set) var appleCredentialState: AppleCredentialState?

    /// Starts following `session`: reads its state now and after each of its events.
    public init(session: AuthSession) {
        let events = session.events()
        let credentialStates = session.appleCredentialStates()
        Task { [weak self] in
            await self?.read(session)
            for await event in events {
                guard let self else { return }
                if case .bootstrapFailed(let error) = event { bootstrapError = error }
                await read(session)
            }
        }
        Task { [weak self] in
            for await _ in credentialStates {
                guard let self else { return }
                await read(session)
            }
        }
    }

    private func read(_ session: AuthSession) async {
        let account = await session.currentAccount
        let lost = await session.isSessionLost
        self.account = account
        isSessionLost = lost
        appleCredentialState = await session.appleCredentialState
        if account != nil { bootstrapError = nil }
    }
}
