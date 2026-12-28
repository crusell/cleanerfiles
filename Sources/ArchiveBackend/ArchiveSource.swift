import Diagnostics
import Foundation
import Synchronization
import VFS

/// The password of an archive, kept as long as its file system.
final class ArchivePassword: Sendable {
    private let known = Mutex<Secret?>(nil)
    private let request: CredentialRequest
    private let ask: ArchiveFS.NeedCredential

    init(request: CredentialRequest, ask: @escaping ArchiveFS.NeedCredential) {
        self.request = request
        self.ask = ask
    }

    /// Calls `read` with the known password, and asks for another as long as it is wrong, up to three times.
    func find<T>(for read: (Secret?) async throws -> T) async throws -> (T, Secret?) {
        var questions = 0
        while true {
            let password = known.withLock { $0 }
            do {
                return (try await read(password), password)
            } catch is WrongPassword {
                let isKnown = forget(password)
                guard questions < 3 else { throw Self.failure }
                // Another read may have asked meanwhile.
                if !isKnown { continue }
                questions += 1
                let answer = try await ask(request)
                known.withLock { $0 = answer }
            }
        }
    }

    /// False when there is another one by now.
    @discardableResult
    func forget(_ password: Secret?) -> Bool {
        known.withLock { known in
            guard known === password else { return false }
            known = nil
            return true
        }
    }

    static let failure = VFSError.authenticationFailed(reason: "Wrong password for the archive")
}

/// The content of an entry. It is only a place in the archive, whose one reader serves all sources.
final class ArchiveSource: ByteSource {
    private struct State {
        var offset: UInt64
        var hasDelivered = false
        /// What the delivered part was decrypted with.
        var password: Secret?
    }

    private let archive: OpenArchive
    private let place: EntryReader.Place
    private let passwords: ArchivePassword
    private let state: Mutex<State>

    init(archive: OpenArchive, place: EntryReader.Place, offset: UInt64, passwords: ArchivePassword) {
        self.archive = archive
        self.place = place
        self.passwords = passwords
        state = Mutex(State(offset: offset))
    }

    func read(upTo count: Int) async throws -> Data? {
        let now = state.withLock { $0 }
        let data: Data
        let password: Secret?
        if now.hasDelivered {
            password = now.password
            do {
                data = try await archive.read(place, at: now.offset, upTo: count, password: password)
            } catch is WrongPassword {
                // What it decrypted to cannot be taken back.
                passwords.forget(password)
                throw ArchivePassword.failure
            }
        } else {
            (data, password) = try await passwords.find {
                try await archive.read(place, at: now.offset, upTo: count, password: $0)
            }
        }
        guard !data.isEmpty else { return nil }
        state.withLock { state in
            state.offset += UInt64(data.count)
            state.hasDelivered = true
            state.password = password
        }
        return data
    }

    /// The reader belongs to the archive.
    func close() async {}
}
