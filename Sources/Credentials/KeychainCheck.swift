#if DEBUG
    import Diagnostics
    import Foundation

    /// The test `XPC_Engine_KeychainIsolation` (testing.md section 12), from inside the real app, because only the app's
    /// own executable gets the entitlement from the provisioning profile.
    public enum KeychainCheck {
        /// The app runs the check in place of itself.
        public static let option = "--keychain-check"

        struct Failure: Error, CustomStringConvertible {
            let description: String
        }

        /// Adds an item of its own, updates it and calls `whileStored` with its account, then deletes it, also after a
        /// failure. It takes no account from outside, so that nobody can use a debug build to read a real password.
        public static func run(whileStored: @Sendable (UUID) async throws -> Void) async throws {
            let store = CredentialStore()
            let id = UUID()
            do {
                for value in ["first", "second"] {
                    try await store.save(secret(value), for: reference(id), name: "Keychain check")
                    try await expect(value, id, in: store)
                }
                try await whileStored(id)
                try await expect("second", id, in: store)
            } catch {
                try? await store.forgetPassword(forConnection: id)
                throw error
            }
            try await store.forgetPassword(forConnection: id)
            try await expect(nil, id, in: store)
        }

        /// What this process gets for the item of a check: `found`, `notFound` or the error.
        public static func lookUp(_ id: UUID) async -> String {
            do {
                return switch try await CredentialStore().secret(for: reference(id)) {
                case .found: "found"
                case .endpointChanged: "endpointChanged"
                case .notFound: "notFound"
                }
            } catch {
                return "\(error)"
            }
        }

        private static func secret(_ value: String) -> Secret { Secret(bytes: Data(value.utf8)) }

        private static func reference(_ id: UUID) -> CredentialReference {
            // No host with a bar, so never nil.
            .connection(id, protocol: .sftp, host: "keychain-check.invalid", port: nil, user: nil)!
        }

        private static func expect(_ value: String?, _ id: UUID, in store: CredentialStore) async throws {
            switch (try await store.secret(for: reference(id)), value) {
            case (.notFound, nil): return
            case (.found(let secret), let value?) where secret.withUnsafeBytes({ Data($0) }) == Data(value.utf8): return
            default: throw Failure(description: "The item does not have the expected contents")
            }
        }
    }
#endif
