import Diagnostics
import Foundation
import Synchronization
import VFS

/// The password of an archive, kept as long as its file system and shared by its sessions.
final class ArchivePassword: Sendable {
    private struct State {
        var known: Secret?
        /// Who waits for the answer to a question of another. nil when no question is open.
        var waiting: [AsyncStream<Void>.Continuation]?
    }

    private let state = Mutex(State())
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
            let password = state.withLock { $0.known }
            do {
                return (try await read(password), password)
            } catch is WrongPassword {
                forget(password)
                guard questions < 3 else { throw Self.failure }
                if try await askUnlessKnown() { questions += 1 }
            }
        }
    }

    /// Asks, or waits for the answer when another read has asked. False without a new answer: there is a password by
    /// now, or the other was cancelled.
    private func askUnlessKnown() async throws -> Bool {
        let (answers, continuation) = AsyncStream<Void>.makeStream()
        let isAsking = state.withLock { state in
            if state.known != nil {
                continuation.finish()
            } else if state.waiting != nil {
                state.waiting?.append(continuation)
            } else {
                state.waiting = []
                return true
            }
            return false
        }
        guard isAsking else {
            var isAnswered = false
            for await _ in answers { isAnswered = true }
            if Task.isCancelled { throw VFSError.cancelled }
            return isAnswered
        }
        do {
            endQuestion(with: try await ask(request))
            return true
        } catch {
            endQuestion(with: nil)
            throw error
        }
    }

    private func endQuestion(with answer: Secret?) {
        state.withLock { state in
            state.known = answer
            for waiter in state.waiting ?? [] {
                if answer != nil { waiter.yield() }
                waiter.finish()
            }
            state.waiting = nil
        }
    }

    /// Unless there is another one by now.
    func forget(_ password: Secret?) {
        state.withLock { if $0.known === password { $0.known = nil } }
    }

    static let failure = VFSError.authenticationFailed(reason: "Wrong password for the archive")
}

/// The content of an entry. It is only a place in the archive, whose reader serves all sources of a session.
final class ArchiveSource: ByteSource {
    private struct State {
        var offset: UInt64
        var hasDelivered = false
        /// What the delivered part was decrypted with.
        var password: Secret?
    }

    private let archive: OpenArchive
    private let role: OpenArchive.Role
    private let place: EntryReader.Place
    private let passwords: ArchivePassword
    private let state: Mutex<State>

    init(
        archive: OpenArchive, role: OpenArchive.Role, place: EntryReader.Place, offset: UInt64,
        passwords: ArchivePassword
    ) {
        self.archive = archive
        self.role = role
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
                data = try await archive.read(place, as: role, at: now.offset, upTo: count, password: password)
            } catch is WrongPassword {
                // What it decrypted to cannot be taken back.
                passwords.forget(password)
                throw ArchivePassword.failure
            }
        } else {
            (data, password) = try await passwords.find {
                try await archive.read(place, as: role, at: now.offset, upTo: count, password: $0)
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
