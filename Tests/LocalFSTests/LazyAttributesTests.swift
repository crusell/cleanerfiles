#if canImport(Darwin)
    import Darwin
    import Foundation
    import TestSupport
    import Testing
    import VFS

    @testable import LocalFS

    @Suite(.tags(.localDisk, .local), .scratchDirectory(in: temporaryDirectory, on: { DiskFileSystem() }))
    struct LocalDisk_Local_Attributes {
        private var scratch: ScratchDirectory {
            get throws { try #require(ScratchDirectory.current) }
        }

        private func url(_ path: VFSPath) -> URL {
            URL(filePath: DiskFileSystem.filePath(path))
        }

        /// The root has firmlinks, such as Users, and mount points, such as dev.
        @Test func theRootAgreesWithStat() async throws {
            let entries = try await LocalFS(listing: .bulk).entries(.root)
            for name in ["Users", "dev"] {
                let entry = try #require(entries.first { $0.name.display == name })
                let status = try await LocalFS().stat(VFSPath.root.appending(name), followSymlinks: false)
                #expect(entry.created == status.created)
                #expect(entry.permissions == status.permissions)
            }
        }

        @Test func aFollowedLinkToAPackageIsAPackage() async throws {
            let directory = try scratch.path
            try await DiskFileSystem().createDirectory(directory.appending("Thing.app"))
            let link = try directory.appending("link")
            try await DiskFileSystem().createSymlink(at: link, target: "Thing.app")
            #expect(try await LocalFS().stat(link, followSymlinks: true).backendSpecific == ["isPackage": "1"])
            #expect(try await LocalFS().stat(link, followSymlinks: false).backendSpecific.isEmpty)
        }

        @Test func tagsTypeAndAllocatedSizeAreRead() async throws {
            let path = try scratch.path.appending("Größe 100%.txt")
            try await DiskFileSystem().writeFile(path, Data("text".utf8))
            var values = URLResourceValues()
            values.tagNames = ["Work", "cfm test"]
            var url = url(path)
            try url.setResourceValues(values)

            let attributes = try await LocalFS().lazyAttributes(of: path)
            #expect(Set(attributes.tags) == ["Work", "cfm test"])
            #expect(attributes.contentType == "public.plain-text")
            #expect(attributes.typeDescription?.isEmpty == false)
            #expect(try #require(attributes.allocatedSize) >= 4)
            #expect(!attributes.isAlias)
            #expect(!attributes.isUbiquitous)
            #expect(attributes.downloadingStatus == nil)
        }

        @Test func anAliasIsNotALink() async throws {
            let directory = try scratch.path
            let file = try directory.appending("file")
            let alias = try directory.appending("alias")
            let link = try directory.appending("link")
            try await DiskFileSystem().writeFile(file, Data("text".utf8))
            let bookmark = try url(file).bookmarkData(options: .suitableForBookmarkFile)
            try URL.writeBookmarkData(bookmark, to: url(alias))
            try await DiskFileSystem().createSymlink(at: link, target: "file")

            #expect(try await LocalFS().lazyAttributes(of: alias).isAlias)
            #expect(try await !LocalFS().lazyAttributes(of: link).isAlias)
            #expect(try await !LocalFS().lazyAttributes(of: file).isAlias)
        }

        @Test func aMissingItemThrows() async throws {
            let name = FileName(raw: Data([0x61, 0xFF, 0x62]))
            for path in [try scratch.path.appending("missing"), try scratch.path.appending("missing").appending(name)] {
                await #expect(throws: VFSError.notFound(path)) { try await LocalFS().lazyAttributes(of: path) }
            }
        }

        /// A `URL` made from text would have U+FFFD in place of the byte, and so name another item.
        @Test func aURLKeepsTheBytesOfThePath() throws {
            let path = try VFSPath.root.appending("d").appending(FileName(raw: Data([0x61, 0xFF, 0x62])))
            #expect(fileURL(path)?.absoluteString == "file:///d/a%FFb")
        }
    }
#endif
