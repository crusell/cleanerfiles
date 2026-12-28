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

        private func setBundleBit(_ path: VFSPath) throws {
            var info = [UInt8](repeating: 0, count: 32)
            info[8] = 0x20
            try #require(setxattr(DiskFileSystem.filePath(path), XATTR_FINDERINFO_NAME, info, info.count, 0, 0) == 0)
        }

        @Test func bothMethodsAndStatAgree() async throws {
            let (directory, disk) = (try scratch.path, DiskFileSystem())
            let locked = try directory.appending("locked")
            for name in ["file", "locked", "hidden"] {
                try await disk.writeFile(directory.appending(name), Data(name.utf8))
            }
            for name in ["folder", "Thing.app", "bundle", "not.a-package"] {
                try await disk.createDirectory(directory.appending(name))
            }
            try setBundleBit(directory.appending("bundle"))
            try await disk.createSymlink(at: directory.appending("link"), target: "Thing.app")
            try #require(chflags(DiskFileSystem.filePath(directory.appending("hidden")), UInt32(UF_HIDDEN)) == 0)
            try #require(chflags(DiskFileSystem.filePath(locked), UInt32(UF_IMMUTABLE)) == 0)
            defer { chflags(DiskFileSystem.filePath(locked), 0) }

            // Not by way of the portable lister: this one was used to the end.
            #expect(try listInBulk(directory, willBlock: { _ in }, isStopped: { false }, deliver: { _ in }))

            var lists: [[FileName: Entry]] = []
            for method in ListingMethod.allCases {
                let fileSystem = LocalFS(listing: method)
                let entries = try await fileSystem.entries(directory)
                for entry in entries {
                    #expect(try await fileSystem.stat(directory.appending(entry.name), followSymlinks: false) == entry)
                }
                lists.append(Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) }))
            }
            #expect(lists[0] == lists[1])
            let entries = lists[0]
            #expect(entries.count == 8)
            for entry in entries.values {
                let isPackage = ["Thing.app", "bundle"].contains(entry.name.display)
                #expect(entry.backendSpecific["isPackage"] == (isPackage ? "1" : nil), "\(entry.name.display)")
                if isPackage { #expect(entry.kind == .directory) }
                #expect(entry.isHidden == (entry.name.display == "hidden"))
                #expect((entry.backendSpecific["isLocked"] == "1") == (entry.name.display == "locked"))
            }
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
