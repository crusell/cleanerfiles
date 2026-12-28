import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import EngineClient

@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Engine_RemoteFileSystem {
    private let engine = EngineDouble()
    private let fileSystem: RemoteFileSystem
    private let path: VFSPath
    private let location: Location

    init() throws {
        fileSystem = RemoteFileSystem(id: .connection(ConnectionID()), client: engine.client())
        path = try VFSPath.root.appending("folder")
        location = Location(fileSystem: fileSystem.id, path: path)
    }

    // MARK: Forwarded calls

    @Test func listIsForwarded() async throws {
        let entries = [Fixture.entry]
        let listing = fileSystem.list(path)
        let channel = try await engine.next()
        let message = try await channel.nextRequest()
        #expect(message.request == .list(location, cursor: nil))
        channel.send(.listingBatch(ListingBatch(requestID: message.id, entries: entries)))
        channel.answer(message.id, .list(batchCount: 1))

        var received: [Entry] = []
        for try await batch in listing { received += batch }
        #expect(received == entries)
    }

    @Test(arguments: [false, true])
    func statIsForwarded(followSymlinks: Bool) async throws {
        let entry = try await answering(.entry(Fixture.entry), to: .stat(location, followSymlinks: followSymlinks)) {
            try await fileSystem.stat(path, followSymlinks: followSymlinks)
        }
        #expect(entry == Fixture.entry)
    }

    @Test func capabilitiesAreForwarded() async throws {
        let capabilities = try await answering(.capabilities(Fixture.capabilities), to: .capabilities(location)) {
            try await fileSystem.capabilities(at: path)
        }
        #expect(capabilities == Fixture.capabilities)
    }

    @Test func makeNameIsForwarded() async throws {
        let name = FileName(raw: Data([0xE5]), display: "å")
        let made = try await answering(.name(name), to: .makeName(fileSystem.id, "å")) {
            try await fileSystem.makeName("å")
        }
        #expect(made == name)
        #expect(made.display == name.display)
    }

    @Test func aWrongKindOfReplyIsAProtocolViolation() async throws {
        let calls: [(Request, @Sendable () async throws -> Void)] = [
            (.stat(location, followSymlinks: false), { _ = try await fileSystem.stat(path, followSymlinks: false) }),
            (.capabilities(location), { _ = try await fileSystem.capabilities(at: path) }),
            (.makeName(fileSystem.id, "a"), { _ = try await fileSystem.makeName("a") }),
        ]
        for (index, (request, call)) in calls.enumerated() {
            do {
                try await answering(.done, to: request, on: index == 0 ? nil : engine.channels[0], call)
                Issue.record("\(request) accepted the reply")
            } catch VFSError.protocolViolation {
            }
        }
    }

    // MARK: Calls that stay in the app

    @Test func aNameWithAZeroByteIsNotSent() async {
        await #expect(throws: VFSError.nameInvalid("a\0b")) { try await fileSystem.makeName("a\0b") }
        #expect(engine.channels.isEmpty)
    }

    @Test func openReadAndOpenWriteAreUnsupported() async {
        await #expect(throws: VFSError.unsupported(operation: "openRead")) {
            _ = try await fileSystem.openRead(path, offset: 0)
        }
        await #expect(throws: VFSError.unsupported(operation: "openWrite")) {
            _ = try await fileSystem.openWrite(path, options: WriteOptions(mode: .create))
        }
        #expect(engine.channels.isEmpty)
    }

    @Test func changesAreUnsupported() async {
        await #expect(throws: VFSError.unsupported(operation: "createDirectory")) {
            try await fileSystem.createDirectory(path)
        }
        await #expect(throws: VFSError.unsupported(operation: "remove")) { try await fileSystem.remove(path) }
        await #expect(throws: VFSError.unsupported(operation: "rename")) {
            try await fileSystem.rename(path, to: path, overwrite: false)
        }
        await #expect(throws: VFSError.unsupported(operation: "setAttributes")) {
            try await fileSystem.setAttributes(path, AttributeChanges())
        }
        #expect(engine.channels.isEmpty)
    }

    // MARK: Helpers

    /// Makes `call`, checks that it sends `request` and gives it `reply`.
    private func answering<Value: Sendable>(
        _ reply: Reply, to request: Request, on session: ChannelDouble? = nil,
        _ call: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let task = Task { try await call() }
        let channel = if let session { session } else { try await engine.next() }
        let message = try await channel.nextRequest()
        #expect(message.request == request)
        channel.answer(message.id, reply)
        return try await task.value
    }

    private enum Fixture {
        static let entry = Entry(
            name: FileName(raw: Data("file".utf8)), kind: .file, size: 3, isHidden: false, backendSpecific: [:])
        static let capabilities = Capabilities(
            caseSensitive: true, resumeRead: true, resumeWrite: false, atomicRename: true,
            sinkPublishesAtomically: false, bulkRemove: false, copyWithinFileSystem: false, checksums: [.md5],
            setModifiedOnWrite: true, setModified: true, posixPermissions: false, symlinks: false, trash: false,
            freeSpace: false, maxConcurrentOperations: 3, readOnly: false, limited: false)
    }
}
