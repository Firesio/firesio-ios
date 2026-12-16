@testable import FiresioAuth
import FiresioCore
import Foundation
import os
import Security
import Testing

/// A Keychain in memory that answers like the real one, with the failures a test asks for.
final class FakeKeychain: KeychainClient {
    struct State: Sendable {
        var items: [String: Data] = [:]
        var accessible: [String: String] = [:]
        var queries: [[String]] = []
        /// Statuses to answer instead of acting, per call kind, first one first.
        var copyStatuses: [OSStatus] = []
        var updateStatuses: [OSStatus] = []
        var addStatuses: [OSStatus] = []
        var deleteStatuses: [OSStatus] = []
        /// Run when an `add` is answered `errSecDuplicateItem`: the other process's item appears.
        var otherProcessSaves: Data?
        /// Account groups the process has the entitlement for (nil: all).
        var entitledGroups: Set<String>?
    }

    let state = OSAllocatedUnfairLock(initialState: State())

    func set(_ change: @Sendable (inout State) -> Void) {
        state.withLock { change(&$0) }
    }

    var items: [String: Data] { state.withLock { $0.items } }
    var queries: [[String]] { state.withLock { $0.queries } }

    /// What a query or an attribute dictionary says, taken out of the dictionary (it is not Sendable).
    private struct Facts: Sendable {
        let key: String
        let group: String?
        let data: Data?
        let accessible: String?
        let names: [String]

        init(_ dictionary: [String: Any]) {
            key = "\(dictionary[kSecAttrService as String] as? String ?? "")|\(dictionary[kSecAttrAccount as String] as? String ?? "")"
            group = dictionary[kSecAttrAccessGroup as String] as? String
            data = dictionary[kSecValueData as String] as? Data
            accessible = dictionary[kSecAttrAccessible as String] as? String
            names = dictionary.keys.sorted()
        }
    }

    private static func refuses(_ facts: Facts, _ state: State) -> Bool {
        guard let group = facts.group, let entitled = state.entitledGroups else { return false }
        return !entitled.contains(group)
    }

    func copy(_ query: [String: Any]) -> (status: OSStatus, data: Data?) {
        let facts = Facts(query)
        return state.withLock { state in
            state.queries.append(facts.names)
            if !state.copyStatuses.isEmpty { return (state.copyStatuses.removeFirst(), nil) }
            if Self.refuses(facts, state) { return (errSecMissingEntitlement, nil) }
            guard let data = state.items[facts.key] else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, data)
        }
    }

    func update(_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus {
        let facts = Facts(query)
        let data = Facts(attributes).data
        return state.withLock { state in
            if !state.updateStatuses.isEmpty { return state.updateStatuses.removeFirst() }
            if Self.refuses(facts, state) { return errSecMissingEntitlement }
            guard state.items[facts.key] != nil else { return errSecItemNotFound }
            state.items[facts.key] = data
            return errSecSuccess
        }
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        let facts = Facts(attributes)
        return state.withLock { state in
            if !state.addStatuses.isEmpty { return state.addStatuses.removeFirst() }
            if Self.refuses(facts, state) { return errSecMissingEntitlement }
            if let other = state.otherProcessSaves {
                state.items[facts.key] = other
                state.otherProcessSaves = nil
                return errSecDuplicateItem
            }
            guard state.items[facts.key] == nil else { return errSecDuplicateItem }
            state.items[facts.key] = facts.data
            state.accessible[facts.key] = facts.accessible
            return errSecSuccess
        }
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        let facts = Facts(query)
        return state.withLock { state in
            if !state.deleteStatuses.isEmpty { return state.deleteStatuses.removeFirst() }
            if Self.refuses(facts, state) { return errSecMissingEntitlement }
            return state.items.removeValue(forKey: facts.key) == nil ? errSecItemNotFound : errSecSuccess
        }
    }
}

@Suite("KeychainSessionStore over a fake Keychain")
struct KeychainSessionStoreTests {
    private func store(_ keychain: FakeKeychain, group: String? = nil, fallback: Bool = false) -> KeychainSessionStore {
        KeychainSessionStore(service: "com.example.app", accessGroup: group, keychain: keychain, retriesWithoutGroup: fallback)
    }

    @Test("a session is kept as JSON, readable after the first unlock only, and read back")
    func roundTrip() throws {
        let keychain = FakeKeychain()
        let store = store(keychain)
        #expect(try store.load() == nil)
        try store.save(storedSession(appleUserID: "u"))
        #expect(try store.load() == storedSession(appleUserID: "u"))
        #expect(keychain.state.withLock { $0.accessible.values.first } == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String))
        try store.save(storedSession(access: "a2", refresh: "r2"))
        #expect(try store.load()?.refreshToken == "r2")
        #expect(keychain.items.count == 1)
    }

    @Test("clear removes it, and removing nothing is not an error")
    func clear() throws {
        let keychain = FakeKeychain()
        let store = store(keychain)
        try store.clear()
        try store.save(storedSession())
        try store.clear()
        #expect(try store.load() == nil)
    }

    @Test("a locked device says locked, never nothing: on load, save and clear")
    func locked() {
        let keychain = FakeKeychain()
        let store = store(keychain)
        keychain.set { $0.copyStatuses = [errSecInteractionNotAllowed] }
        #expect(throws: SessionStoreError.locked) { try store.load() }
        keychain.set { $0.updateStatuses = [errSecInteractionNotAllowed] }
        #expect(throws: SessionStoreError.locked) { try store.save(storedSession()) }
        keychain.set { $0.deleteStatuses = [errSecInteractionNotAllowed] }
        #expect(throws: SessionStoreError.locked) { try store.clear() }
    }

    @Test("another Keychain failure is failed(status:), and data that is not a session is corrupt")
    func failures() {
        let keychain = FakeKeychain()
        let store = store(keychain)
        keychain.set { $0.copyStatuses = [errSecAuthFailed] }
        #expect(throws: SessionStoreError.failed(status: errSecAuthFailed)) { try store.load() }
        keychain.set { $0.updateStatuses = [errSecParam] }
        #expect(throws: SessionStoreError.failed(status: errSecParam)) { try store.save(storedSession()) }

        keychain.set { $0.items = ["com.example.app|firesio.session.v1": Data("not json".utf8)] }
        #expect(throws: SessionStoreError.corrupt) { try store.load() }
    }

    @Test("two processes saving a first session at once: the duplicate is an update after all")
    func duplicateAfterUpdate() throws {
        let keychain = FakeKeychain()
        let other = try FiresioJSON.makeEncoder().encode(storedSession(access: "other", refresh: "rother"))
        keychain.set { $0.otherProcessSaves = other }
        let store = store(keychain)
        try store.save(storedSession(access: "mine", refresh: "rmine"))
        #expect(try store.load()?.accessToken == "mine")
        #expect(keychain.items.count == 1)
    }

    @Test("the access group is in every query, and a simulator without the entitlement uses the app's own group")
    func accessGroup() throws {
        let keychain = FakeKeychain()
        keychain.set { $0.entitledGroups = [] }
        let strict = store(keychain, group: "ABC.group.app")
        #expect(throws: SessionStoreError.failed(status: errSecMissingEntitlement)) { try strict.load() }
        #expect(throws: SessionStoreError.failed(status: errSecMissingEntitlement)) { try strict.save(storedSession()) }
        #expect(keychain.queries.allSatisfy { $0.contains(kSecAttrAccessGroup as String) })

        let simulator = store(keychain, group: "ABC.group.app", fallback: true)
        try simulator.save(storedSession())
        #expect(try simulator.load() == storedSession())
        try simulator.clear()
        #expect(try simulator.load() == nil)
    }
}
