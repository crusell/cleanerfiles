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

    /// Calls `read` with the known password, and asks for another as long as it is wrong: three times, or not at all
    /// when a wrong one shows too late.
    func with<T>(canAsk: Bool, _ read: (Secret?) async throws -> T) async throws -> T {
        var questions = 0
        while true {
            let password = known.withLock { $0 }
            do {
                return try await read(password)
            } catch is WrongPassword {
                let isReplaced = known.withLock { known in
                    // Another read may have asked meanwhile.
                    guard known === password else { return true }
                    known = nil
                    return false
                }
                guard canAsk, questions < 3 else {
                    throw VFSError.authenticationFailed(reason: "Wrong password for the archive")
                }
                if isReplaced { continue }
                questions += 1
                let answer = try await ask(request)
                known.withLock { $0 = answer }
            }
        }
    }
}

/// The content of an entry. It is only a place in the archive, whose one reader serves all sources.
final class ArchiveSource: ByteSource {
    private struct State {
        var offset: UInt64
        var hasDelivered = false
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
        // What a wrong password decrypted to cannot be taken back.
        let data = try await passwords.with(canAsk: !now.hasDelivered) {
            try await archive.read(place, at: now.offset, upTo: count, password: $0)
        }
        guard !data.isEmpty else { return nil }
        state.withLock { state in
            state.offset += UInt64(data.count)
            state.hasDelivered = true
        }
        return data
    }

    /// The reader belongs to the archive.
    func close() async {}
}
