import Foundation
import Testing
import VFS

/// The directory of the running test (`testing.md` section 3.4).
public struct ScratchDirectory: Sendable {
    public let fileSystem: any FileSystem
    public let path: VFSPath

    @TaskLocal public static var current: ScratchDirectory?
}

/// Creates a directory before each test, and deletes it with its content afterwards.
public struct ScratchDirectoryTrait: TestTrait, SuiteTrait, TestScoping {
    private let parent: VFSPath
    private let fileSystem: @Sendable () async throws -> any FileSystem

    public init(
        in parent: VFSPath = .root, on fileSystem: @escaping @Sendable () async throws -> any FileSystem
    ) {
        self.parent = parent
        self.fileSystem = fileSystem
    }

    /// On a suite, each test gets its own directory.
    public var isRecursive: Bool { true }

    public func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        let fileSystem = try await fileSystem()
        let path = try parent.appending("scratch-\(UUID().uuidString)")
        try await fileSystem.createDirectory(path)
        let result: Result<Void, any Error>
        do {
            try await ScratchDirectory.$current.withValue(ScratchDirectory(fileSystem: fileSystem, path: path)) {
                try await function()
            }
            result = .success(())
        } catch {
            result = .failure(error)
        }
        // A task of its own, so that a cancelled test still cleans up.
        let cleanup = await Task { try await fileSystem.removeTree(path) }.result
        try result.get()
        try cleanup.get()
    }
}

extension Trait where Self == ScratchDirectoryTrait {
    public static func scratchDirectory(
        in parent: VFSPath = .root, on fileSystem: @escaping @Sendable () async throws -> any FileSystem
    ) -> Self {
        ScratchDirectoryTrait(in: parent, on: fileSystem)
    }
}
