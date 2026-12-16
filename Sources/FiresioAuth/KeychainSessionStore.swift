import FiresioCore
import Foundation
import Security

/// The Keychain calls the store makes (`SecItem*`), so tests give a fake and the store's rules
/// (the access group, a locked device, the race between two processes) are tested without a Keychain.
protocol KeychainClient: Sendable {
    func copy(_ query: [String: Any]) -> (status: OSStatus, data: Data?)
    func update(_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus
    func add(_ attributes: [String: Any]) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
}

/// The real Keychain.
struct SystemKeychain: KeychainClient {
    func copy(_ query: [String: Any]) -> (status: OSStatus, data: Data?) {
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        return (status, found as? Data)
    }

    func update(_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        SecItemAdd(attributes as CFDictionary, nil)
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}

/// Keeps the session in the Keychain: one generic password item holding the session as JSON.
///
/// Readable after the first unlock, so a background task can use the session, and never backed up
/// to another device (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`): an anonymous session
/// belongs to this device's App Attest key. Before the first unlock after a restart `load` throws
/// `.locked`, never "no session", so `AuthSession` does not make a new account in its place.
public final class KeychainSessionStore: SessionStore {
    /// The Keychain service (`kSecAttrService`), usually the app's bundle id.
    public let service: String
    /// The item's account name (`kSecAttrAccount`).
    public let key: String
    /// The access group shared with the app's extensions (`$(AppIdentifierPrefix)group`), or `nil`
    /// for the app's default group.
    public let accessGroup: String?

    private let keychain: any KeychainClient
    private let retriesWithoutGroup: Bool

    /// - Parameters:
    ///   - service: the Keychain service, for example the app's bundle id.
    ///   - accessGroup: a `keychain-access-groups` entry to share the session with extensions.
    ///   - key: the item's name; change it only to keep two sessions apart.
    public convenience init(service: String, accessGroup: String? = nil, key: String = "firesio.session.v1") {
        self.init(service: service, accessGroup: accessGroup, key: key, keychain: SystemKeychain(), retriesWithoutGroup: Self.isSimulator)
    }

    init(service: String, accessGroup: String?, key: String = "firesio.session.v1", keychain: any KeychainClient, retriesWithoutGroup: Bool) {
        self.service = service
        self.accessGroup = accessGroup
        self.key = key
        self.keychain = keychain
        self.retriesWithoutGroup = retriesWithoutGroup
    }

    public func load() throws(SessionStoreError) -> FiresioSession? {
        var status = read(includeGroup: true)
        if case .missingEntitlement = status.outcome, retriesWithoutGroup, accessGroup != nil {
            status = read(includeGroup: false)
        }
        switch status.outcome {
        case .found(let data):
            guard let session = try? FiresioJSON.makeDecoder().decode(FiresioSession.self, from: data) else {
                throw .corrupt
            }
            return session
        case .notFound:
            return nil
        case .locked:
            throw .locked
        case .missingEntitlement, .other:
            throw .failed(status: status.code)
        }
    }

    public func save(_ session: FiresioSession) throws(SessionStoreError) {
        guard let data = try? FiresioJSON.makeEncoder().encode(session) else { throw .corrupt }
        var status = write(data, includeGroup: true)
        if status == errSecMissingEntitlement, retriesWithoutGroup, accessGroup != nil {
            status = write(data, includeGroup: false)
        }
        if status == errSecInteractionNotAllowed { throw .locked }
        guard status == errSecSuccess else { throw .failed(status: status) }
    }

    public func clear() throws(SessionStoreError) {
        var status = keychain.delete(query(includeGroup: true))
        if status == errSecMissingEntitlement, retriesWithoutGroup, accessGroup != nil {
            status = keychain.delete(query(includeGroup: false))
        }
        if status == errSecInteractionNotAllowed { throw .locked }
        guard status == errSecSuccess || status == errSecItemNotFound else { throw .failed(status: status) }
    }

    // MARK: - Keychain calls

    /// An unsigned simulator build has no access-group entitlement: it keeps the item in the app's
    /// own group instead. A device build never does (a missing entitlement there is a real error).
    private static var isSimulator: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }

    private enum ReadOutcome {
        case found(Data)
        case notFound
        case locked
        case missingEntitlement
        case other
    }

    private func query(includeGroup: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        if includeGroup, let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    private func read(includeGroup: Bool) -> (outcome: ReadOutcome, code: Int32) {
        var request = query(includeGroup: includeGroup)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, data) = keychain.copy(request)
        switch status {
        case errSecSuccess:
            guard let data else { return (.other, status) }
            return (.found(data), status)
        case errSecItemNotFound: return (.notFound, status)
        case errSecInteractionNotAllowed: return (.locked, status)
        case errSecMissingEntitlement: return (.missingEntitlement, status)
        default: return (.other, status)
        }
    }

    private func write(_ data: Data, includeGroup: Bool) -> OSStatus {
        let base = query(includeGroup: includeGroup)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updated = keychain.update(base, attributes)
        guard updated == errSecItemNotFound else { return updated }
        var insert = base
        insert.merge(attributes) { _, new in new }
        let added = keychain.add(insert)
        // Two processes saved a first session at once: the other one added the item between our update
        // and our add. The item is there now, so this save is an update after all.
        guard added == errSecDuplicateItem else { return added }
        return keychain.update(base, attributes)
    }
}
