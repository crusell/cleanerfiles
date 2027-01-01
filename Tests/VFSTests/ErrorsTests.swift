import Foundation
import TestSupport
import Testing
import VFS

private enum CaseName: CaseIterable {
    case notFound, alreadyExists, permissionDenied, notADirectory, isADirectory, directoryNotEmpty
    case insufficientSpace, quotaExceeded, nameInvalid, readOnly, unsupported, authenticationFailed
    case hostKeyRejected, certificateRejected, connectionLost, timedOut, serverBusy, hostNotFound
    case connectionRefused, cancelled, protocolViolation, other
}

/// Exhaustive on purpose: a new case does not compile until it has a name, and the name makes
/// `theListCoversEveryCase` fail until `allCases` has the case too.
private func caseName(_ error: VFSError) -> CaseName {
    switch error {
    case .notFound: .notFound
    case .alreadyExists: .alreadyExists
    case .permissionDenied: .permissionDenied
    case .notADirectory: .notADirectory
    case .isADirectory: .isADirectory
    case .directoryNotEmpty: .directoryNotEmpty
    case .insufficientSpace: .insufficientSpace
    case .quotaExceeded: .quotaExceeded
    case .nameInvalid: .nameInvalid
    case .readOnly: .readOnly
    case .unsupported: .unsupported
    case .authenticationFailed: .authenticationFailed
    case .hostKeyRejected: .hostKeyRejected
    case .certificateRejected: .certificateRejected
    case .connectionLost: .connectionLost
    case .timedOut: .timedOut
    case .serverBusy: .serverBusy
    case .hostNotFound: .hostNotFound
    case .connectionRefused: .connectionRefused
    case .cancelled: .cancelled
    case .protocolViolation: .protocolViolation
    case .other: .other
    }
}

private func allCases() throws -> [VFSError] {
    let path = try VFSPath(components: [FileName(raw: Data([0x61, 0xFF]))])
    return [
        .notFound(path), .alreadyExists(path), .permissionDenied(path), .notADirectory(path),
        .isADirectory(path), .directoryNotEmpty(path), .insufficientSpace, .quotaExceeded,
        .nameInvalid("name"), .readOnly, .unsupported(operation: "trash"),
        .authenticationFailed(reason: "no"), .hostKeyRejected, .certificateRejected(reason: "expired"),
        .connectionLost, .timedOut, .serverBusy(), .hostNotFound("example.org"), .connectionRefused, .cancelled,
        .protocolViolation(detail: "bad"), .other(domain: "ftp", code: -550, message: "failed"),
    ]
}

/// Every case that carries text, with `text` in each text field.
private func errorsWithText(_ text: String) -> [VFSError] {
    [
        .nameInvalid(text), .unsupported(operation: text), .authenticationFailed(reason: text),
        .certificateRejected(reason: text), .hostNotFound(text), .protocolViolation(detail: text),
        .other(domain: text, code: 1, message: text),
    ]
}

/// Implements only the required operations.
private struct MinimalFileSystem: FileSystem {
    let id = FileSystemID.local

    func capabilities(at path: VFSPath) async throws -> Capabilities { throw VFSError.cancelled }
    func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry { throw VFSError.cancelled }
    func makeName(_ display: String) async throws -> FileName { throw VFSError.cancelled }
    func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource { throw VFSError.cancelled }
    func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink { throw VFSError.cancelled }
    func createDirectory(_ path: VFSPath) async throws {}
    func remove(_ path: VFSPath) async throws { throw VFSError.notFound(path) }
    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {}
    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {}
}

/// Implements only the required operations.
private struct MinimalSink: ByteSink {
    func write(_ data: Data) async throws {}
    func finish() async throws {}
    func abort() async {}
}

private func expectUnsupported(_ name: String, _ operation: () async throws -> Void) async {
    await #expect(throws: VFSError.unsupported(operation: name)) { try await operation() }
}

@Suite(.tags(.unit, .vfs))
struct Unit_VFS_Errors {
    @Test func theListCoversEveryCase() throws {
        #expect(try Set(allCases().map(caseName)) == Set(CaseName.allCases))
    }

    @Test func exactlyThreeCasesAreRetryable() throws {
        let retryable = try allCases().filter(\.isRetryable).map(caseName)
        #expect(retryable == [.connectionLost, .timedOut, .serverBusy])
    }

    @Test func everyCaseRoundTrips() throws {
        for error in try allCases() {
            for decoded in try roundTrips(error) {
                #expect(decoded == error, "\(caseName(error))")
            }
        }
    }

    /// The journal and the other process can hold anything. A wait that makes no sense must not cost the error.
    @Test(
        arguments: [
            ("{}", nil), (#"{"retryAfter":null}"#, nil), (#"{"retryAfter":0}"#, 0), (#"{"retryAfter":2}"#, 2),
            (#"{"retryAfter":300}"#, 300), (#"{"retryAfter":301}"#, 300), (#"{"retryAfter":-1}"#, nil),
            (#"{"retryAfter":2.5}"#, nil), (#"{"retryAfter":99999999999999999999}"#, nil),
            (#"{"retryAfter":"2"}"#, nil),
            (#"{"retryAfter":{"a":1}}"#, nil), (#"{"retryAfter":[2]}"#, nil), (#"{"later":2}"#, nil),
        ] as [(String, Int?)])
    func aDamagedWaitIsReadAsNone(form: String, expected: Int?) throws {
        let decoded = try JSONDecoder().decode(VFSError.self, from: Data(#"{"serverBusy":\#(form)}"#.utf8))
        #expect(decoded == .serverBusy(retryAfter: expected))
    }

    @Test(arguments: [(nil, nil), (0, 0), (2, 2), (301, 300), (.max, 300), (-1, nil)] as [(Int?, Int?)])
    func theWaitOfABusyServerIsWrittenWithItsLimit(seconds: Int?, expected: Int?) throws {
        for decoded in try roundTrips(VFSError.serverBusy(retryAfter: seconds)) {
            #expect(decoded == .serverBusy(retryAfter: expected))
        }
    }

    /// As a journal of an earlier build has it.
    @Test func withoutAWaitTheFormIsTheOldOne() throws {
        #expect(
            String(decoding: try JSONEncoder().encode(VFSError.serverBusy()), as: UTF8.self) == #"{"serverBusy":{}}"#)
    }

    @Test(arguments: [
        ("\u{1B}[2J", "\\u{1B}[2J"),
        (String(repeating: "x", count: 600), String(repeating: "x", count: 512)),
        ("\u{1B}" + String(repeating: "x", count: 600), "\\u{1B}" + String(repeating: "x", count: 506)),
    ])
    func everyTextIsCleanedInBothDirections(input: String, expected: String) throws {
        for (error, cleaned) in zip(errorsWithText(input), errorsWithText(expected)) {
            for decoded in try roundTrips(error) {
                #expect(decoded == cleaned, "\(caseName(error))")
            }
        }

        // A peer that does not clean: the raw text is put into the encoded form.
        let rawText = String(decoding: try JSONEncoder().encode(input), as: UTF8.self)
        for (template, cleaned) in zip(errorsWithText("TEXT"), errorsWithText(expected)) {
            let json = String(decoding: try JSONEncoder().encode(template), as: UTF8.self)
                .replacingOccurrences(of: "\"TEXT\"", with: rawText)
            let decoded = try JSONDecoder().decode(VFSError.self, from: Data(json.utf8))
            #expect(decoded == cleaned, "\(caseName(template))")
        }
    }

    @Test func pathsKeepTheirRawBytes() throws {
        let path = try VFSPath(components: [FileName(raw: Data("a\u{1B}\r\n".utf8))])
        for decoded in try roundTrips(VFSError.notFound(path)) {
            #expect(decoded == .notFound(path))
        }
    }

    @Test func optionalOperationsThrowUnsupportedByDefault() async {
        let fileSystem: any FileSystem = MinimalFileSystem()
        let root = VFSPath.root
        await expectUnsupported("copyWithinFileSystem") {
            try await fileSystem.copyWithinFileSystem(root, to: root, progress: nil)
        }
        await expectUnsupported("checksum") { _ = try await fileSystem.checksum(root, algorithm: .md5) }
        await expectUnsupported("freeSpace") { _ = try await fileSystem.freeSpace(at: root) }
        await expectUnsupported("trash") { _ = try await fileSystem.trash(root) }
        await expectUnsupported("removeMany") { _ = try await fileSystem.removeMany([root]) }
        await expectUnsupported("resumableWriteOffset") {
            _ = try await fileSystem.resumableWriteOffset(root, uploadID: "id")
        }
        await expectUnsupported("createSymlink") { try await fileSystem.createSymlink(at: root, target: "x") }
    }

    /// A backend that needs no kind and no upload id keeps the defaults.
    @Test(arguments: [false, true])
    func removeByKindIsRemoveByDefault(isDirectory: Bool) async throws {
        let fileSystem: any FileSystem = MinimalFileSystem()
        await #expect(throws: VFSError.notFound(.root)) {
            try await fileSystem.remove(.root, isDirectory: isDirectory)
        }
        let sink: any ByteSink = MinimalSink()
        #expect(await sink.uploadID == nil)
        #expect(WriteOptions(mode: .truncate).uploadID == nil)
    }
}
