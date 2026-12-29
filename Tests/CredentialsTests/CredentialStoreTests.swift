import Credentials
import Diagnostics
import Foundation
import Security
import Synchronization
import TestSupport
import Testing

private let group = "W6GD3S4634.org.crusell.cleanerfiles"
private let passwordService = "org.crusell.cleanerfiles.password"
private let s3Service = "org.crusell.cleanerfiles.s3-secret"
private let passphraseService = "org.crusell.cleanerfiles.key-passphrase"

private let classKey = kSecClass as String
private let serviceKey = kSecAttrService as String
private let accountKey = kSecAttrAccount as String
private let groupKey = kSecAttrAccessGroup as String
private let synchronizableKey = kSecAttrSynchronizable as String
private let dataProtectionKey = kSecUseDataProtectionKeychain as String
private let bindingKey = kSecAttrGeneric as String
private let valueKey = kSecValueData as String

private func secret(_ text: String) -> Secret { Secret(bytes: Array(text.utf8)) }

private func text(_ lookup: CredentialLookup) -> String? {
    guard case .found(let secret) = lookup else { return nil }
    return secret.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
}

private func isNotFound(_ lookup: CredentialLookup) -> Bool {
    if case .notFound = lookup { true } else { false }
}

private func isEndpointChanged(_ lookup: CredentialLookup) -> Bool {
    if case .endpointChanged = lookup { true } else { false }
}

private func connection(
    _ id: UUID, _ proto: CredentialProtocol = .sftp, host: String = "example.com", port: UInt16? = 22,
    user: String? = "alice"
) throws -> CredentialReference {
    try #require(CredentialReference.connection(id, protocol: proto, host: host, port: port, user: user))
}

private let passphrase = CredentialReference.keyPassphrase(
    path: "/Users/example/.ssh/id_ed25519", home: "/Users/example")

/// An item as it would be in the keychain, put there without the store.
private func item(
    service: String = passwordService, account: String, synchronizable: Bool = false,
    binding: String? = "v1|sftp|example.com|22|alice"
) -> [String: any Sendable] {
    var item: [String: any Sendable] = [
        classKey: kSecClassGenericPassword as String, serviceKey: service, accountKey: account, groupKey: group,
        synchronizableKey: synchronizable, valueKey: Data("planted-fake".utf8),
    ]
    if let binding { item[bindingKey] = Data(binding.utf8) }
    return item
}

extension InMemoryKeychain {
    fileprivate var accounts: [String] { items.compactMap { $0[accountKey] as? String } }
}

@Suite(.tags(.unit, .app))
struct Unit_App_CredentialsBinding {
    private let keychain = InMemoryKeychain()
    private let id = UUID()

    @Test func anEqualBindingReturnsTheSecret() async throws {
        let store = CredentialStore(keychain: keychain)
        try await store.save(secret("fake-1"), for: connection(id), name: "Example")
        #expect(try await text(store.secret(for: connection(id))) == "fake-1")
        #expect(try await text(store.secret(for: connection(id, host: "EXAMPLE.com"))) == "fake-1")
    }

    @Test func anyOtherEndpointGetsNoSecret() async throws {
        let store = CredentialStore(keychain: keychain)
        try await store.save(secret("fake-1"), for: connection(id), name: "Example")
        let others = [
            try connection(id, .ftp), try connection(id, host: "evil.example.com"), try connection(id, port: 2222),
            try connection(id, port: nil), try connection(id, user: "bob"), try connection(id, user: nil),
        ]
        for other in others {
            let lookup = try await store.secret(for: other)
            #expect(isEndpointChanged(lookup))
            #expect(!String(reflecting: lookup).contains("fake-1"))
        }
        #expect(try await text(store.secret(for: connection(id))) == "fake-1", "a mismatch keeps the item")
        #expect(keychain.calls.filter { $0.kind == .update || $0.kind == .delete }.isEmpty)
    }

    @Test(arguments: [nil, "", "v1|sftp|example.com|22", "garbage"])
    func aMissingOrMalformedBindingGetsNoSecret(binding: String?) async throws {
        keychain.insert(item(account: id.uuidString, binding: binding))
        let store = CredentialStore(keychain: keychain)
        #expect(try await isEndpointChanged(store.secret(for: connection(id))))
        #expect(keychain.items.count == 1)
    }

    @Test func aSynchronizableItemIsCheckedToo() async throws {
        keychain.insert(item(account: id.uuidString, synchronizable: true))
        let store = CredentialStore(keychain: keychain)
        #expect(try await text(store.secret(for: connection(id))) == "planted-fake")
        #expect(try await isEndpointChanged(store.secret(for: connection(id, host: "evil.example.com"))))
    }

    @Test func rebindFollowsAnEditOfTheUser() async throws {
        let store = CredentialStore(keychain: keychain)
        try await store.save(secret("fake-1"), for: connection(id), name: "Example")
        #expect(try await store.rebind(connection(id), to: connection(id, .webdav, host: "new.example.com")))
        #expect(try await text(store.secret(for: connection(id, .webdav, host: "new.example.com"))) == "fake-1")
        #expect(try await isEndpointChanged(store.secret(for: connection(id))))
        #expect(keychain.items.first?[kSecAttrDescription as String] as? String == "WebDAV password")
    }

    /// CloudKit changed the host, then the user edits only the port.
    @Test func rebindNeedsTheOldBindingToMatch() async throws {
        let store = CredentialStore(keychain: keychain)
        try await store.save(secret("fake-1"), for: connection(id), name: "Example")
        let tampered = try connection(id, host: "evil.example.com")
        let edited = try connection(id, host: "evil.example.com", port: 2222)
        #expect(try await !store.rebind(tampered, to: edited))
        #expect(try await isEndpointChanged(store.secret(for: edited)))
        #expect(try await text(store.secret(for: connection(id))) == "fake-1")
        #expect(!keychain.calls.contains { $0.kind == .update })
    }

    @Test func rebindChangesNothingWithoutAMatchingItem() async throws {
        let store = CredentialStore(keychain: keychain)
        #expect(try await !store.rebind(connection(id), to: connection(id, port: 2222)), "no item")
        try await store.save(secret("fake-1"), for: connection(id), name: "Example")
        #expect(try await !store.rebind(connection(id), to: connection(id, .s3)), "another service")
        #expect(try await !store.rebind(connection(id), to: connection(UUID())), "another account")
        #expect(try await text(store.secret(for: connection(id))) == "fake-1")
        #expect(!keychain.calls.contains { $0.kind == .update })
    }

    @Test func rebindLeavesASynchronizableItemAlone() async throws {
        keychain.insert(item(account: id.uuidString, synchronizable: true))
        let store = CredentialStore(keychain: keychain)
        #expect(try await !store.rebind(connection(id), to: connection(id, port: 2222)))
        #expect(try await text(store.secret(for: connection(id))) == "planted-fake")
    }
}

/// The rows of security.md section 5.4 that do not involve sync.
@Suite(.tags(.unit, .app))
struct Unit_App_CredentialsLifecycle {
    private let keychain = InMemoryKeychain()
    private let id = UUID()

    @Test func saveWritesTheAttributesOfTheTable() async throws {
        let store = CredentialStore(keychain: keychain)
        try await store.save(secret("fake-1"), for: connection(id), name: "Example")
        let saved = try #require(keychain.items.first)
        #expect(saved[classKey] as? String == kSecClassGenericPassword as String)
        #expect(saved[groupKey] as? String == group)
        #expect(saved[serviceKey] as? String == passwordService)
        #expect(saved[accountKey] as? String == id.uuidString)
        #expect(saved[valueKey] as? Data == Data("fake-1".utf8))
        #expect(saved[bindingKey] as? Data == Data("v1|sftp|example.com|22|alice".utf8))
        #expect(saved[kSecAttrLabel as String] as? String == "CleanerFiles: Example")
        #expect(saved[kSecAttrDescription as String] as? String == "SFTP password")
        #expect(saved[synchronizableKey] as? Bool == false)
        #expect(
            saved[kSecAttrAccessible as String] as? String == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
    }

    @Test func aSecondSaveReplacesSecretAndBinding() async throws {
        var old = item(account: id.uuidString)
        old[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock as String
        keychain.insert(old)
        let store = CredentialStore(keychain: keychain)
        let new = try connection(id, .ftp, host: "new.example.com", port: 21)
        try await store.save(secret("fake-2"), for: new, name: "Renamed")
        #expect(try await text(store.secret(for: new)) == "fake-2")
        #expect(try await isEndpointChanged(store.secret(for: connection(id))))
        #expect(keychain.items.count == 1)
        let saved = try #require(keychain.items.first)
        #expect(saved[kSecAttrLabel as String] as? String == "CleanerFiles: Renamed")
        #expect(saved[kSecAttrDescription as String] as? String == "FTP password")
        #expect(
            saved[kSecAttrAccessible as String] as? String == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
    }

    @Test func aRejectedSecretIsKeptUntilANewOneIsSaved() async throws {
        let store = CredentialStore(keychain: keychain)
        try await store.save(secret("fake-old"), for: connection(id), name: "Example")
        for _ in 0..<3 { #expect(try await text(store.secret(for: connection(id))) == "fake-old") }
        try await store.save(secret("fake-new"), for: connection(id), name: "Example")
        #expect(try await text(store.secret(for: connection(id))) == "fake-new")
    }

    @Test func deletingAConnectionRemovesAllItsItemsOnly() async throws {
        let store = CredentialStore(keychain: keychain)
        let other = UUID()
        try await store.save(secret("fake-1"), for: connection(id), name: "Example")
        try await store.save(secret("fake-2"), for: connection(id, .s3), name: "Example")
        keychain.insert(item(account: id.uuidString, synchronizable: true))
        try await store.save(secret("fake-3"), for: connection(other), name: "Other")
        try await store.save(secret("fake-4"), for: passphrase, name: "id_ed25519")
        try await store.deleteAll(forConnection: id)
        #expect(keychain.accounts == [other.uuidString, "~/.ssh/id_ed25519"])
        try await store.deleteAll(forConnection: id)
    }

    @Test func deletingAConnectionTriesBothServices() async throws {
        keychain.setFixedStatus(errSecInteractionNotAllowed)
        let store = CredentialStore(keychain: keychain)
        await #expect(throws: CredentialError.locked) { try await store.deleteAll(forConnection: id) }
        #expect(keychain.calls.map(\.kind) == [.delete, .delete])
        #expect(keychain.calls.compactMap { $0.dictionary[serviceKey] as? String } == [passwordService, s3Service])
    }

    @Test func forgetRemovesOneItem() async throws {
        let store = CredentialStore(keychain: keychain)
        let other = UUID()
        try await store.save(secret("fake-3"), for: connection(other), name: "Other")
        try await store.save(secret("fake-1"), for: connection(id), name: "Example")
        try await store.save(secret("fake-2"), for: passphrase, name: "id_ed25519")
        // The endpoint is another one by now, which must not keep the item from being forgotten.
        try await store.forget(connection(id, host: "new.example.com"))
        #expect(keychain.accounts == [other.uuidString, "~/.ssh/id_ed25519"])
        #expect(try await isNotFound(store.secret(for: connection(id))))
        try await store.forget(connection(id))
        try await store.forget(passphrase)
        #expect(keychain.accounts == [other.uuidString])
    }
}

@Suite(.tags(.unit, .app))
struct Unit_App_CredentialsSweep {
    private struct LoadFailed: Error {}

    private let keychain = InMemoryKeychain()
    private let known = UUID()
    private let orphan = UUID()

    @Test func removesOnlyLocalOrphansOfConnections() async throws {
        let lowercased = known.uuidString.lowercased()
        keychain.insert(item(account: orphan.uuidString))
        keychain.insert(item(service: s3Service, account: orphan.uuidString.lowercased()))
        let kept = [
            item(account: known.uuidString), item(service: s3Service, account: lowercased),
            item(account: orphan.uuidString, synchronizable: true),
            item(service: passphraseService, account: "~/.ssh/id_ed25519"),
            item(service: passphraseService, account: orphan.uuidString),
            item(account: "not a UUID"),
        ]
        for item in kept { keychain.insert(item) }
        let store = CredentialStore(keychain: keychain)
        try await store.sweepOrphans { [known] in [known] }
        #expect(keychain.accounts == kept.compactMap { $0[accountKey] as? String })
        #expect(
            keychain.items.map { $0[synchronizableKey] as? Bool } == kept.map { $0[synchronizableKey] as? Bool })
    }

    @Test func aFailedLoadDeletesNothing() async throws {
        keychain.insert(item(account: orphan.uuidString))
        let store = CredentialStore(keychain: keychain)
        await #expect(throws: LoadFailed.self) { try await store.sweepOrphans { throw LoadFailed() } }
        #expect(keychain.items.count == 1)
        #expect(!keychain.calls.contains { $0.kind == .delete })
    }

    @Test func anEmptyListDeletesNothing() async throws {
        keychain.insert(item(account: orphan.uuidString))
        let store = CredentialStore(keychain: keychain)
        try await store.sweepOrphans { [] }
        #expect(keychain.items.count == 1)
        #expect(!keychain.calls.contains { $0.kind == .delete })
    }

    /// The items are listed before the connections are loaded, so the secret of a new connection is
    /// never an orphan.
    @Test func aSecretSavedDuringTheLoadSurvivesAStaleList() async throws {
        keychain.insert(item(account: orphan.uuidString))
        keychain.insert(item(account: known.uuidString))
        let store = CredentialStore(keychain: keychain)
        let new = UUID()
        let reference = try connection(new)
        try await store.sweepOrphans { [keychain, known] in
            #expect(keychain.calls.map(\.kind) == [.read, .read])
            #expect(
                keychain.calls.compactMap { $0.dictionary[serviceKey] as? String } == [passwordService, s3Service])
            try await store.save(secret("fake-new"), for: reference, name: "New")
            return [known]
        }
        #expect(keychain.accounts == [known.uuidString, new.uuidString])
        #expect(try await text(store.secret(for: reference)) == "fake-new")
    }

    @Test func aFailedListingDeletesNothing() async throws {
        keychain.setFixedStatus(errSecMissingEntitlement)
        let store = CredentialStore(keychain: keychain)
        await #expect(throws: CredentialError.missingEntitlement) {
            try await store.sweepOrphans { [known] in
                Issue.record("the connections are loaded after a failed listing")
                return [known]
            }
        }
    }
}

@Suite(.tags(.unit, .app))
struct Unit_App_CredentialsQueries {
    private let keychain = InMemoryKeychain()
    private let id = UUID()

    private enum Scope { case local, any }

    /// Checks every call recorded since the last check. `reads` and `deletes` say which items those may see.
    /// The first `listings` calls are those of the sweep, the only ones that may leave out the account.
    private func checkCalls(
        _ kinds: [InMemoryKeychain.Call.Kind], reads: Scope = .local, deletes: Scope = .any, readsData: Bool = false,
        listings: Int = 0, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let calls = keychain.takeCalls()
        #expect(calls.map(\.kind) == kinds, sourceLocation: sourceLocation)
        for (index, call) in calls.enumerated() {
            let query = call.dictionary
            let isListing = index < listings
            #expect((query[accountKey] as? String == nil) == isListing, sourceLocation: sourceLocation)
            #expect(
                (query[kSecMatchLimit as String] as? String == kSecMatchLimitAll as String) == isListing,
                sourceLocation: sourceLocation)
            #expect(query[classKey] as? String == kSecClassGenericPassword as String, sourceLocation: sourceLocation)
            #expect(query[dataProtectionKey] as? Bool == true, sourceLocation: sourceLocation)
            #expect(query[groupKey] as? String == group, sourceLocation: sourceLocation)
            #expect(
                [passwordService, s3Service, passphraseService].contains(query[serviceKey] as? String),
                sourceLocation: sourceLocation)
            let scope: Scope =
                switch call.kind {
                case .add, .update: .local
                case .read: reads
                case .delete: deletes
                }
            switch scope {
            case .local:
                #expect(query[synchronizableKey] as? Bool == false, sourceLocation: sourceLocation)
            case .any:
                #expect(
                    query[synchronizableKey] as? String == kSecAttrSynchronizableAny as String,
                    sourceLocation: sourceLocation)
            }
            #expect(
                (query[kSecReturnData as String] != nil) == (call.kind == .read && readsData),
                sourceLocation: sourceLocation)
            if call.kind == .delete {
                #expect(query[kSecMatchLimit as String] == nil, sourceLocation: sourceLocation)
            }
            #expect((call.attributesToUpdate != nil) == (call.kind == .update), sourceLocation: sourceLocation)
            for key in [synchronizableKey, serviceKey, accountKey, groupKey] {
                #expect(call.attributesToUpdate?[key] == nil, sourceLocation: sourceLocation)
            }
        }
    }

    @Test func everyQueryStatesWhichItemsItMeans() async throws {
        let store = CredentialStore(keychain: keychain)
        let reference = try connection(id)
        let edited = try connection(id, port: 2222)

        _ = try await store.secret(for: reference)
        checkCalls([.read], reads: .any, readsData: true)
        try await store.rebind(reference, to: edited)
        checkCalls([.read])
        try await store.forget(reference)
        checkCalls([.delete])

        try await store.save(secret("fake-1"), for: reference, name: "Example")
        checkCalls([.add])
        try await store.save(secret("fake-2"), for: reference, name: "Example")
        checkCalls([.add, .update])
        _ = try await store.secret(for: reference)
        _ = try await store.secret(for: edited)
        checkCalls([.read, .read], reads: .any, readsData: true)
        try await store.rebind(reference, to: edited)
        checkCalls([.read, .update])
        try await store.sweepOrphans { [UUID()] }
        checkCalls([.read, .read, .delete], deletes: .local, listings: 2)
        try await store.sweepOrphans { [UUID()] }
        checkCalls([.read, .read], listings: 2)
        try await store.deleteAll(forConnection: id)
        checkCalls([.delete, .delete])
        try await store.save(secret("fake-3"), for: passphrase, name: "id_ed25519")
        try await store.save(secret("fake-4"), for: passphrase, name: "id_ed25519")
        checkCalls([.add, .add, .update])
    }

    @Test(arguments: [errSecMissingEntitlement, errSecInteractionNotAllowed, errSecDuplicateItem, errSecIO])
    func alsoWhenTheKeychainFails(status: OSStatus) async throws {
        keychain.setFixedStatus(status)
        let store = CredentialStore(keychain: keychain)
        let reference = try connection(id)
        await #expect(throws: CredentialError.self) { try await store.secret(for: reference) }
        checkCalls([.read], reads: .any, readsData: true)
        await #expect(throws: CredentialError.self) {
            try await store.save(secret("fake-1"), for: reference, name: "Example")
        }
        checkCalls(status == errSecDuplicateItem ? [.add, .update] : [.add])
        await #expect(throws: CredentialError.self) {
            try await store.rebind(reference, to: connection(id, port: 2222))
        }
        checkCalls([.read])
        await #expect(throws: CredentialError.self) { try await store.forget(reference) }
        checkCalls([.delete])
        await #expect(throws: CredentialError.self) { try await store.deleteAll(forConnection: id) }
        checkCalls([.delete, .delete])
        await #expect(throws: CredentialError.self) { try await store.sweepOrphans { [UUID()] } }
        checkCalls([.read], listings: 1)
    }
}

@Suite(.tags(.unit, .app))
struct Unit_App_CredentialsErrors {
    private let keychain = InMemoryKeychain()

    @Test(arguments: [
        (errSecMissingEntitlement, CredentialError.missingEntitlement),
        (errSecInteractionNotAllowed, .locked),
        (errSecIO, .unexpected(errSecIO)),
    ])
    func statusesAreToldApart(status: OSStatus, error: CredentialError) async throws {
        keychain.setFixedStatus(status)
        let store = CredentialStore(keychain: keychain)
        let reference = try connection(UUID())
        await #expect(throws: error) { try await store.secret(for: reference) }
        await #expect(throws: error) { try await store.save(secret("fake-1"), for: reference, name: "Example") }
    }

    @Test func aMissingEntitlementIsLoggedOnce() async throws {
        let lines = Mutex<[String]>([])
        let log = Log(.credentials) { line in lines.withLock { $0.append("\(line.level)") } }
        let store = CredentialStore(keychain: keychain, log: log)
        let reference = try connection(UUID())
        keychain.setFixedStatus(errSecMissingEntitlement)
        for _ in 0..<3 {
            await #expect(throws: CredentialError.missingEntitlement) { try await store.secret(for: reference) }
        }
        #expect(lines.withLock { $0 } == ["error"])
        keychain.setFixedStatus(errSecIO)
        for _ in 0..<2 {
            await #expect(throws: CredentialError.unexpected(errSecIO)) { try await store.secret(for: reference) }
        }
        #expect(lines.withLock { $0 } == ["error", "error", "error"])
    }

    @Test func noItemIsNotAnError() async throws {
        let store = CredentialStore(keychain: keychain)
        #expect(try await isNotFound(store.secret(for: connection(UUID()))))
    }

    @Test func successWithoutAnItemIsAnError() async throws {
        keychain.setFixedStatus(errSecSuccess)
        let store = CredentialStore(keychain: keychain)
        let reference = try connection(UUID())
        await #expect(throws: CredentialError.unexpected(errSecInternalError)) {
            try await store.secret(for: reference)
        }
    }

    @Test func anItemWithoutAValueIsAnError() async throws {
        let id = UUID()
        var broken = item(account: id.uuidString)
        broken[valueKey] = nil
        keychain.insert(broken)
        let store = CredentialStore(keychain: keychain)
        let reference = try connection(id)
        await #expect(throws: CredentialError.unexpected(errSecInternalError)) {
            try await store.secret(for: reference)
        }
    }

    @Test func descriptionsShowNoSecret() {
        let values: [Any] = [
            CredentialLookup.found(secret("fake-1")), CredentialLookup.notFound, CredentialLookup.endpointChanged,
            CredentialError.missingEntitlement, CredentialError.locked, CredentialError.unexpected(errSecIO),
        ]
        for value in values {
            #expect(!String(describing: value).contains("fake-1"))
            #expect(!String(reflecting: value).contains("fake-1"))
        }
        #expect(String(describing: values[0]).contains("<redacted>"))
    }

    @Test func resultsOfTheKeychainBecomeItems() {
        let one: NSDictionary = [accountKey: "a"]
        #expect(keychainItems(from: one).compactMap { $0[accountKey] as? String } == ["a"])
        let two: NSArray = [[accountKey: "a"], [accountKey: "b"]]
        #expect(keychainItems(from: two).compactMap { $0[accountKey] as? String } == ["a", "b"])
        #expect(keychainItems(from: nil).isEmpty)
        #expect(keychainItems(from: Data("fake-1".utf8)).isEmpty)
    }
}

@Suite(.tags(.unit, .app))
struct Unit_App_CredentialsInMemoryKeychain {
    private let keychain = InMemoryKeychain()

    /// Otherwise the other suites would not notice a query that forgets the attribute.
    @Test func aQueryWithoutTheAttributeSeesOnlyLocalItems() {
        keychain.insert(item(account: "synced", synchronizable: true))
        var query = item(account: "synced", binding: nil)
        query[valueKey] = nil
        query[synchronizableKey] = nil
        #expect(keychain.delete(query) == errSecItemNotFound)
        query[synchronizableKey] = kSecAttrSynchronizableAny as String
        #expect(keychain.delete(query) == errSecSuccess)
    }

    @Test func localAndSynchronizableItemsAreDistinct() {
        #expect(keychain.add(item(account: "a")) == errSecSuccess)
        #expect(keychain.add(item(account: "a", synchronizable: true)) == errSecSuccess)
        #expect(keychain.add(item(account: "a")) == errSecDuplicateItem)
        #expect(keychain.items.count == 2)
    }

    @Test func dataIsReturnedOnlyOnRequest() {
        keychain.insert(item(account: "a"))
        keychain.insert(item(account: "b"))
        var query: [String: any Sendable] = [
            classKey: kSecClassGenericPassword as String, serviceKey: passwordService,
            kSecReturnAttributes as String: true, kSecMatchLimit as String: kSecMatchLimitAll as String,
        ]
        let all = keychain.copyMatching(query)
        #expect(all.items.compactMap { $0[accountKey] as? String } == ["a", "b"])
        #expect(all.items.allSatisfy { $0[valueKey] == nil })
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne as String
        #expect(keychain.copyMatching(query).items.compactMap { $0[valueKey] as? Data } == [Data("planted-fake".utf8)])
    }
}
