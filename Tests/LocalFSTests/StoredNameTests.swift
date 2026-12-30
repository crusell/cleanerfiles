#if canImport(Darwin)
    import Darwin
    import EngineProtocol
    import Foundation
    import TestSupport
    import Testing
    import TransferEngine
    import VFS

    @testable import LocalFS

    /// Which spelling `stat` gives (transfers.md section 9.5).
    @Suite(.tags(.localDisk, .local), DiskImageTrait([.apfs, .apfsCaseSensitive, .hfsPlus, .exFAT]))
    struct LocalDisk_Local_StoredName {
        private let disk = DiskFileSystem()

        private func name(_ path: VFSPath, followSymlinks: Bool = false) async throws -> String {
            try await LocalFS().stat(path, followSymlinks: followSymlinks).name.display
        }

        private func hardLink(_ path: VFSPath, _ other: VFSPath) throws {
            // Not `link`, which can follow a symlink.
            let result = linkat(
                AT_FDCWD, DiskFileSystem.filePath(path), AT_FDCWD, DiskFileSystem.filePath(other), 0)
            try #require(result == 0)
        }

        @Test(arguments: [VolumeFormat.apfs, .hfsPlus, .exFAT])
        func theStoredSpellingIsGiven(_ format: VolumeFormat) async throws {
            let directory = try await LocalDisk_Local_Mutations.directory(format)
            try await disk.writeFile(directory.appending("README.md"), Data("x".utf8))
            try await disk.createDirectory(directory.appending("Folder"))
            for asked in ["readme.md", "README.md", "Readme.MD"] {
                #expect(try await name(directory.appending(asked)) == "README.md")
                #expect(try await name(directory.appending(asked), followSymlinks: true) == "README.md")
            }
            #expect(try await name(directory.appending("FOLDER")) == "Folder")
        }

        /// The name is byte for byte the one that a listing gives. A volume can store another Unicode form than the one
        /// that the file was made with.
        @Test(arguments: [VolumeFormat.apfs, .hfsPlus, .exFAT])
        func theFormIsThatOfAListing(_ format: VolumeFormat) async throws {
            let directory = try await LocalDisk_Local_Mutations.directory(format)
            try await disk.writeFile(directory.appending("R\u{e9}sum\u{e9}.txt"), Data("x".utf8))
            let listed = try #require(
                try await LocalFS().entries(directory).first { !$0.name.raw.starts(with: [0x2e]) })
            for asked in ["r\u{e9}sum\u{e9}.txt", "RE\u{301}SUM\u{c9}.TXT"] {
                let entry = try await LocalFS().stat(directory.appending(asked), followSymlinks: false)
                #expect(entry.name == listed.name)
            }
        }

        @Test func whereCaseCountsNothingChanges() async throws {
            let directory = try await LocalDisk_Local_Mutations.directory(.apfsCaseSensitive)
            for name in ["README.md", "readme.md"] {
                let path = try directory.appending(name)
                try await disk.writeFile(path, Data("x".utf8))
                #expect(try await self.name(path) == name)
            }
        }

        /// Asked in turn, because the system remembers a name of the file. The last two differ by case only.
        @Test(arguments: [VolumeFormat.apfs, .hfsPlus])
        func everyHardLinkHasItsOwnName(_ format: VolumeFormat) async throws {
            let directory = try await LocalDisk_Local_Mutations.directory(format)
            let other = try directory.appending("other")
            try await disk.createDirectory(other)
            let first = try directory.appending("README.md")
            try await disk.writeFile(first, Data("x".utf8))
            try hardLink(first, directory.appending("Second.txt"))
            try hardLink(first, other.appending("ReadMe.md"))
            for _ in 0..<2 {
                #expect(try await name(directory.appending("second.TXT")) == "Second.txt")
                #expect(try await name(directory.appending("readme.md")) == "README.md")
                #expect(try await name(other.appending("readme.md")) == "ReadMe.md")
            }
        }

        /// The link is named, not what it leads to, also when it has two names itself.
        @Test func aSymlinkKeepsItsOwnName() async throws {
            let directory = try await LocalDisk_Local_Mutations.directory(.apfs)
            let other = try directory.appending("other")
            try await disk.createDirectory(other)
            try await disk.writeFile(directory.appending("Target"), Data("x".utf8))
            let link = try directory.appending("Link")
            try #require(symlink("Target", DiskFileSystem.filePath(link)) == 0)
            #expect(try await name(directory.appending("link")) == "Link")
            #expect(try await name(directory.appending("link"), followSymlinks: true) == "Link")
            try hardLink(link, other.appending("lINK"))
            #expect(try await name(other.appending("link")) == "lINK")
            #expect(try await name(directory.appending("link")) == "Link")
        }

        /// The system gives the name of the volume for it.
        @Test func aMountPointHasTheNameOfItsFolder() async throws {
            let mountPoint = try #require(DiskImages.current?.mountPoints[.apfs])
            let path = try DiskFileSystem.path(mountPoint)
            #expect(try await LocalFS().stat(path, followSymlinks: false).name == path.components.last)
        }

        @Test(arguments: [VolumeFormat.apfs, .exFAT])
        func afterReplaceTheIncomingSpellingStays(_ format: VolumeFormat) async throws {
            let from = try await LocalDisk_Local_Mutations.directory(.apfs)
            let to = try await LocalDisk_Local_Mutations.directory(format)
            let source = try from.appending("Readme.md")
            try await disk.writeFile(source, Data("new".utf8))
            try await disk.writeFile(to.appending("README.md"), Data("old".utf8))
            let item = TransferItem(
                item: JobItem(
                    id: 1, jobID: UUID(), kind: .file, action: .copy,
                    source: Location(fileSystem: .local, path: source),
                    destination: Location(fileSystem: .local, path: try to.appending("Readme.md")), size: 3,
                    bytesDone: 0, state: .running, lastError: nil, conflict: nil, resultPath: nil, resultSnapshot: nil,
                    wasServerSide: false, verification: .notRun, warnings: [], previousAttributes: nil))
            let work = ItemWork(
                item: item, phase: .start,
                spec: JobSpec(
                    operation: .copy(sources: [], destinationDirectory: Location(fileSystem: .local, path: to)),
                    conflictPolicy: .overwrite),
                source: LocalFS(), destination: LocalFS(), control: RunControl(speedLimit: nil), save: { _ in })
            _ = try await DataPath().perform(work)
            #expect(try contents(of: to) == ["Readme.md": "new"])
        }
    }
#endif
