import Foundation

/// Which account the person's session belongs to, and when that changes (`AuthSession` is one).
///
/// A library that keeps something per account (`BillingEngine`'s offline snapshot) asks it, so
/// what one account had is never served to another after a switch (Sign in with Apple `auto` that
/// moves the device to the account that already had the Apple ID, a logout).
public protocol SessionAccountSource: Sendable {
    /// The id of the account of the session now; `nil` when there is none.
    func currentAccountID() async -> String?
    /// A new stream of the account id each time it changes from now on (`nil` after logout).
    func accountIDChanges() -> AsyncStream<String?>
}
