import Diagnostics
import Foundation
import Security

public enum CredentialLookup: Sendable {
    case found(Secret)
    case notFound
    /// An item exists but is bound to another endpoint. The secret is not returned.
    case endpointChanged
}

public enum CredentialError: Error, Hashable, Sendable {
    /// The app is not signed with the keychain access group. Not the same as "no item".
    case missingEntitlement
    /// The keychain is locked.
    case locked
    case unexpected(OSStatus)

    init(_ status: OSStatus) {
        self =
            switch status {
            case errSecMissingEntitlement: .missingEntitlement
            case errSecInteractionNotAllowed: .locked
            default: .unexpected(status)
            }
    }
}

/// The secrets of saved connections and key files, in the data protection keychain (security.md section 5). It writes
/// local items only, and never falls back to the file-based keychain.
public actor CredentialStore {
    /// Which items a call means. There is no case for synchronizable items alone, so none can be created.
    private enum Scope {
        case local, localAndSynchronizable
    }

    private enum Operation: String {
        case add, read, update, delete
    }

    private let keychain: any Keychain
    private let log: Log
    private var hasLoggedMissingEntitlement = false

    public init() {
        self.init(keychain: SystemKeychain())
    }

    package init(keychain: any Keychain, log: Log = Log(.credentials)) {
        self.keychain = keychain
        self.log = log
    }

    /// Never changes or deletes the item, also not when it is bound to another endpoint.
    public func secret(for reference: CredentialReference) throws(CredentialError) -> CredentialLookup {
        // Which item this returns when the account has both a local and a synchronizable one is not defined yet: that
        // row of security.md section 5.4 belongs to M8-T03. The binding check applies to either.
        var query = Self.query(reference.service, account: reference.account, scope: .localAndSynchronizable)
        query[kSecReturnData as String] = true
        guard let item = try read(query).first else { return .notFound }
        guard item[kSecAttrGeneric as String] as? Data == reference.binding else { return .endpointChanged }
        guard let value = item[kSecValueData as String] as? Data else {
            throw failure(.read, errSecInternalError)
        }
        return .found(Secret(bytes: value))
    }

    /// Call only for a saved connection, and only after the server accepted the secret. The connection editor is the
    /// exception: there the user asks for the secret to be stored before any login. `name` is the connection name, or
    /// the key file name for a passphrase; it is used in the label only.
    public func save(
        _ secret: Secret, for reference: CredentialReference, name: String
    ) throws(CredentialError) {
        let query = Self.query(reference.service, account: reference.account, scope: .local)
        let contents: [String: any Sendable] = [
            kSecValueData as String: secret.withUnsafeBytes { Data($0) },
            kSecAttrGeneric as String: reference.binding,
            kSecAttrLabel as String: "CleanerFiles: \(name)",
            kSecAttrDescription as String: reference.itemDescription,
            // Also behind a locked screen, or a transfer that loses its connection at night could not log in again.
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String,
        ]
        let status = keychain.add(query.merging(contents) { _, new in new })
        if status == errSecDuplicateItem {
            try check(.update, keychain.update(query, to: contents))
        } else {
            try check(.add, status)
        }
    }

    /// For an edit the user made in the editor on this Mac, never for a change from CloudKit. Rewrites the binding only
    /// if the stored one equals that of `old`: otherwise a host that CloudKit changed would get the password as soon as
    /// the user edits the port. Returns whether it did.
    @discardableResult
    public func rebind(
        _ old: CredentialReference, to new: CredentialReference
    ) throws(CredentialError) -> Bool {
        guard old.service == new.service, old.account == new.account else { return false }
        let query = Self.query(old.service, account: old.account, scope: .local)
        guard let item = try read(query).first, item[kSecAttrGeneric as String] as? Data == old.binding else {
            return false
        }
        // The description names the protocol, which the edit may have changed.
        let contents: [String: any Sendable] = [
            kSecAttrGeneric as String: new.binding, kSecAttrDescription as String: new.itemDescription,
        ]
        try check(.update, keychain.update(query, to: contents))
        return true
    }

    /// Forget Passphrase. No item is not an error.
    public func forgetPassphrase(path: String) throws(CredentialError) {
        let reference = CredentialReference.keyPassphrase(path: path)
        try delete([Self.query(reference.service, account: reference.account, scope: .localAndSynchronizable)])
    }

    /// Forget Password, and the connection was deleted. Both its password and its S3 secret go, whatever they are bound
    /// to, because the protocol or address may have changed since. No item is not an error.
    public func forgetPassword(forConnection id: UUID) throws(CredentialError) {
        try delete(
            [CredentialService.password, .s3Secret].map {
                Self.query($0, account: id.uuidString, scope: .localAndSynchronizable)
            })
    }

    /// The launch sweep: deletes the local passwords and S3 secrets whose connection no longer exists.
    ///
    /// `savedConnections` must throw when the connections could not be read; nothing is deleted then. An empty set
    /// deletes nothing either, because `ConnectionLibrary` also reports a missing file as an empty list.
    ///
    /// The items are listed before the connections are loaded. A connection is saved before its secret, so the
    /// connection of every listed item is in a list loaded afterwards, and the secret of a connection created
    /// meanwhile is not listed.
    public func sweepOrphans(savedConnections: @Sendable () async throws -> Set<UUID>) async throws {
        var listed: [(service: CredentialService, account: String, id: UUID)] = []
        for service in [CredentialService.password, .s3Secret] {
            for item in try read(Self.query(service, account: nil, scope: .local), limit: kSecMatchLimitAll) {
                // An account that is not a UUID was not written by this code.
                if let account = item[kSecAttrAccount as String] as? String, let id = UUID(uuidString: account) {
                    listed.append((service, account, id))
                }
            }
        }
        let saved = try await savedConnections()
        guard !saved.isEmpty else {
            log.info("Orphaned keychain items were not looked for, because the list of connections is empty")
            return
        }
        let orphans = listed.filter { !saved.contains($0.id) }
        try delete(orphans.map { Self.query($0.service, account: $0.account, scope: .local) })
    }

    /// The part that every call has in common. A query that does not state `kSecAttrSynchronizable` would silently
    /// ignore synchronizable items, so `scope` has no default.
    private static func query(
        _ service: CredentialService, account: String?, scope: Scope
    ) -> [String: any Sendable] {
        var query: [String: any Sendable] = [
            kSecClass as String: kSecClassGenericPassword as String,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessGroup as String: "W6GD3S4634.org.crusell.cleanerfiles",
            kSecAttrService as String: service.rawValue,
        ]
        switch scope {
        case .local: query[kSecAttrSynchronizable as String] = false
        case .localAndSynchronizable:
            query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny as String
        }
        if let account { query[kSecAttrAccount as String] = account }
        return query
    }

    /// Empty when there is no such item.
    private func read(
        _ query: [String: any Sendable], limit: CFString = kSecMatchLimitOne
    ) throws(CredentialError) -> [[String: Any]] {
        var query = query
        query[kSecMatchLimit as String] = limit as String
        query[kSecReturnAttributes as String] = true
        let (status, items) = keychain.copyMatching(query)
        if status == errSecItemNotFound { return [] }
        try check(.read, status)
        guard !items.isEmpty else { throw failure(.read, errSecInternalError) }
        return items
    }

    /// Tries every query, then throws the first error.
    private func delete(_ queries: [[String: any Sendable]]) throws(CredentialError) {
        var firstError: CredentialError?
        for query in queries {
            let status = keychain.delete(query)
            guard status != errSecSuccess, status != errSecItemNotFound else { continue }
            let error = failure(.delete, status)
            firstError = firstError ?? error
        }
        if let firstError { throw firstError }
    }

    private func check(_ operation: Operation, _ status: OSStatus) throws(CredentialError) {
        guard status == errSecSuccess else { throw failure(operation, status) }
    }

    private func failure(_ operation: Operation, _ status: OSStatus) -> CredentialError {
        let error = CredentialError(status)
        // A bundle without the entitlement fails every call, so one line says it all.
        if error == .missingEntitlement {
            guard !hasLoggedMissingEntitlement else { return error }
            hasLoggedMissingEntitlement = true
        }
        log.error("Keychain \(.public(operation.rawValue)) failed with status \(.public(String(status)))")
        return error
    }
}
