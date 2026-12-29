import Foundation
import Security
import Synchronization

/// A keychain for tests. It behaves like the data protection keychain where `CredentialStore` depends on it, keeps the
/// items in the order they were added, and records every call.
package final class InMemoryKeychain: Keychain {
    package struct Call: Sendable {
        package enum Kind: Sendable { case add, read, update, delete }

        package let kind: Kind
        /// The attributes of an add, otherwise the query.
        package let dictionary: [String: any Sendable]
        package var attributesToUpdate: [String: any Sendable]?
    }

    private struct State {
        var items: [[String: any Sendable]] = []
        var calls: [Call] = []
        var fixedStatus: OSStatus?
    }

    private let state = Mutex(State())

    package init() {}

    package var items: [[String: any Sendable]] { state.withLock { $0.items } }
    package var calls: [Call] { state.withLock { $0.calls } }

    /// The calls since the last time, which are then forgotten.
    package func takeCalls() -> [Call] {
        state.withLock { state in
            defer { state.calls = [] }
            return state.calls
        }
    }

    /// Puts an item in without a recorded call. It may be one that `CredentialStore` never writes.
    package func insert(_ item: [String: any Sendable]) {
        state.withLock { $0.items.append(item) }
    }

    /// From now on every call only returns this status. Nil ends it.
    package func setFixedStatus(_ status: OSStatus?) {
        state.withLock { $0.fixedStatus = status }
    }

    package func add(_ attributes: [String: any Sendable]) -> OSStatus {
        state.withLock { state in
            state.calls.append(Call(kind: .add, dictionary: attributes))
            if let status = state.fixedStatus { return status }
            var item = attributes
            item[kSecUseDataProtectionKeychain as String] = nil
            item[kSecAttrSynchronizable as String] = isSynchronizable(attributes)
            let key = [kSecAttrService, kSecAttrAccount, kSecAttrAccessGroup, kSecAttrSynchronizable] as [CFString]
            let exists = state.items.contains { other in
                key.allSatisfy { isEqual(other[$0 as String], item[$0 as String]) }
            }
            guard !exists else { return errSecDuplicateItem }
            state.items.append(item)
            return errSecSuccess
        }
    }

    package func copyMatching(_ query: [String: any Sendable]) -> (status: OSStatus, items: [[String: Any]]) {
        let (status, items): (OSStatus, [[String: any Sendable]]) = state.withLock { state in
            state.calls.append(Call(kind: .read, dictionary: query))
            if let status = state.fixedStatus { return (status, []) }
            var found = state.items.filter { matches($0, query) }
            guard !found.isEmpty else { return (errSecItemNotFound, []) }
            if query[kSecMatchLimit as String] as? String != kSecMatchLimitAll as String { found = [found[0]] }
            // Without the attributes the keychain returns no dictionaries.
            guard query[kSecReturnAttributes as String] as? Bool == true else { return (errSecSuccess, []) }
            if query[kSecReturnData as String] as? Bool != true {
                for index in found.indices { found[index][kSecValueData as String] = nil }
            }
            return (errSecSuccess, found)
        }
        return (status, items)
    }

    package func update(_ query: [String: any Sendable], to attributes: [String: any Sendable]) -> OSStatus {
        state.withLock { state in
            state.calls.append(Call(kind: .update, dictionary: query, attributesToUpdate: attributes))
            if let status = state.fixedStatus { return status }
            let found = state.items.indices.filter { matches(state.items[$0], query) }
            for index in found { state.items[index].merge(attributes) { _, new in new } }
            return found.isEmpty ? errSecItemNotFound : errSecSuccess
        }
    }

    package func delete(_ query: [String: any Sendable]) -> OSStatus {
        state.withLock { state in
            state.calls.append(Call(kind: .delete, dictionary: query))
            if let status = state.fixedStatus { return status }
            let count = state.items.count
            state.items.removeAll { matches($0, query) }
            return state.items.count == count ? errSecItemNotFound : errSecSuccess
        }
    }
}

/// A query without `kSecAttrSynchronizable` sees only local items, as in the real keychain.
private func matches(_ item: [String: any Sendable], _ query: [String: any Sendable]) -> Bool {
    let any = query[kSecAttrSynchronizable as String] as? String == kSecAttrSynchronizableAny as String
    guard any || isSynchronizable(item) == isSynchronizable(query) else { return false }
    return [kSecClass, kSecAttrService, kSecAttrAccount, kSecAttrAccessGroup].allSatisfy { key in
        query[key as String] == nil || isEqual(item[key as String], query[key as String])
    }
}

private func isSynchronizable(_ dictionary: [String: any Sendable]) -> Bool {
    dictionary[kSecAttrSynchronizable as String] as? Bool ?? false
}

private func isEqual(_ first: (any Sendable)?, _ second: (any Sendable)?) -> Bool {
    first as? AnyHashable == second as? AnyHashable
}
