#if canImport(Darwin)
    import Darwin
    import Foundation
    import TestSupport
    import Testing
    import VFS

    @testable import LocalFS

    /// The errors are made up: no test opens a protected folder.
    @Suite(.tags(.unit, .local), .scratchDirectory(in: temporaryDirectory, on: { DiskFileSystem() }))
    struct Unit_Local_PrivacyDenial {
        private func failure(_ path: String = "/Users/me/Documents/a") throws -> OpenFailure {
            OpenFailure(
                code: EPERM, owner: 501, group: 20, mode: 0o600, user: 501, groups: [20],
                path: try DiskFileSystem.path(path), home: try DiskFileSystem.path("/Users/me"),
                isOnExternalVolume: false)
        }

        @Test(arguments: [
            "/Users/me/Desktop", "/Users/me/Documents", "/Users/me/Documents/a/b", "/Users/me/Downloads/a",
            "/Users/me/Library", "/Users/me/Library/Containers/com.example.app",
            "/Users/me/Library/CloudStorage/Example/a", "/Users/me/Library/Mobile Documents",
        ])
        func aProtectedFolderIsAPrivacyDenial(_ path: String) throws {
            #expect(try failure(path).isPrivacyDenial)
        }

        @Test(arguments: [
            "/", "/Users", "/Users/me", "/Users/me/Documents2", "/Users/me/Documents2/a",
            "/Users/me/Projects/Documents",
            "/Users/me2/Documents", "/Users/other", "/Users/other/Documents/a", "/Users/other/Library", "/Library",
            "/Documents",
        ])
        func anyOtherFolderIsNot(_ path: String) throws {
            #expect(try !failure(path).isPrivacyDenial)
        }

        @Test func aRemovableOrNetworkVolumeIsProtected() throws {
            var failure = try failure("/Volumes/Disk/a")
            #expect(!failure.isPrivacyDenial)
            failure.isOnExternalVolume = true
            #expect(failure.isPrivacyDenial)
        }

        @Test(arguments: [EACCES, ENOENT, EIO, 0])
        func anotherErrorIsNot(_ code: Int32) throws {
            var failure = try failure()
            failure.code = code
            #expect(!failure.isPrivacyDenial)
        }

        /// As the system does, only the first class that fits the user counts.
        @Test(
            arguments: [
                (501, 20, 0o400, true), (501, 20, 0o377, false),
                (0, 20, 0o040, true), (0, 20, 0o737, false),
                (0, 0, 0o004, true), (0, 0, 0o773, false),
            ] as [(UInt32, UInt32, UInt16, Bool)])
        func theModeMustAllowReading(_ owner: UInt32, _ group: UInt32, _ mode: UInt16, _ expected: Bool) throws {
            var failure = try failure()
            (failure.owner, failure.group, failure.mode) = (owner, group, mode)
            #expect(failure.isPrivacyDenial == expected)
        }

        /// The permissions refuse `stat` with `EACCES`, so when it fails with `EPERM` too, they are not the reason.
        @Test func anItemWhoseModeIsRefusedTooIsAPrivacyDenial() throws {
            var failure = try failure("/Users/me/Documents/a/b")
            failure.mode = nil
            #expect(failure.isPrivacyDenial)
            failure.path = try DiskFileSystem.path("/Users/me/Projects/a")
            #expect(!failure.isPrivacyDenial)
        }

        @Test func ordinaryItemsAreNotPrivacyDenials() async throws {
            let scratch = try #require(ScratchDirectory.current)
            let path = try scratch.path.appending("file")
            #expect(await !LocalFS().isPrivacyDenial(at: path))
            try await scratch.fileSystem.writeFile(path, Data("x".utf8))
            #expect(await !LocalFS().isPrivacyDenial(at: path))
            try #require(chmod(DiskFileSystem.filePath(path), 0) == 0)
            #expect(await !LocalFS().isPrivacyDenial(at: path))
        }

        @Test func theInternalDiskIsNotAnExternalVolume() throws {
            #expect(!volumeIsExternal(.root))
            #expect(!volumeIsExternal(try VFSPath.root.appending("missing")))
        }
    }
#endif
