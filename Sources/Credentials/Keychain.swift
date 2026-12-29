import Foundation
import Security

/// The four keychain calls. The dictionaries have the keys and values that `SecItem.h` documents.
package protocol Keychain: Sendable {
    func add(_ attributes: [String: any Sendable]) -> OSStatus
    func copyMatching(_ query: [String: any Sendable]) -> (status: OSStatus, items: [[String: Any]])
    func update(_ query: [String: any Sendable], to attributes: [String: any Sendable]) -> OSStatus
    func delete(_ query: [String: any Sendable]) -> OSStatus
}

/// The keychain gives one dictionary for a limit of one, an array otherwise, and nothing when it found nothing.
package func keychainItems(from result: Any?) -> [[String: Any]] {
    switch result {
    case let item as [String: Any]: [item]
    case let items as [[String: Any]]: items
    default: []
    }
}

/// The keychain of the user. Unit tests use `InMemoryKeychain` instead.
package struct SystemKeychain: Keychain {
    package init() {}

    package func add(_ attributes: [String: any Sendable]) -> OSStatus {
        SecItemAdd(attributes as CFDictionary, nil)
    }

    package func copyMatching(_ query: [String: any Sendable]) -> (status: OSStatus, items: [[String: Any]]) {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, keychainItems(from: result))
    }

    package func update(_ query: [String: any Sendable], to attributes: [String: any Sendable]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    package func delete(_ query: [String: any Sendable]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}
