import Foundation
import LocalFS
import TestSupport
import Testing
import VFS

@testable import AppCore

/// On a volume that Spotlight does not index. But for one test the index is replaced by one that knows nothing, so that
/// the tests do not depend on Spotlight running.
@Suite(.tags(.localDisk, .local), .timeLimit(.minutes(2)), DiskImageTrait([.apfs]))
struct LocalDisk_Local_Search {
    /// A new folder on the image with these files, and folders, which end in a slash. Parents come first.
    private func folder(_ paths: String...) async throws -> VFSPath {
        let disk = DiskFileSystem()
        let mountPoint = try #require(DiskImages.current?.mountPoints[.apfs])
        let folder = try DiskFileSystem.path(mountPoint).appending(UUID().uuidString)
        try await disk.createDirectory(folder)
        for path in paths {
            let place = try DiskFileSystem.path(DiskFileSystem.filePath(folder) + "/" + path)
            if path.hasSuffix("/") {
                try await disk.createDirectory(place)
            } else {
                try await disk.writeFile(place, Data())
            }
        }
        return folder
    }

    /// The paths are relative to the folder and sorted.
    private func result(
        _ text: String, in folder: VFSPath, includesHidden: Bool = false, limits: SearchLimits = SearchLimits(),
        indexed: @escaping LocalSearch.Indexed = { _ in AsyncStream { $0.finish() } }
    ) async -> SearchResult {
        let search = LocalSearch(fileSystem: LocalFS(), limits: limits, indexed: indexed)
        let request = SearchRequest(.name(text, below: folder), includesHidden: includesHidden)
        var result = await SearchResult(search.events(for: request))
        let prefix = DiskFileSystem.filePath(folder) + "/"
        #expect(result.paths.allSatisfy { $0.hasPrefix(prefix) })
        result.paths = result.paths.map { String($0.dropFirst(prefix.count)) }.sorted()
        return result
    }

    @Test(arguments: ["resume", "RÉSUMÉ", "re\u{301}sume\u{301}"])
    func caseAndDiacriticsAreIgnored(_ text: String) async throws {
        let folder = try await folder(
            "Résumé.txt", "my RESUME.pdf", "other", "resum", "sub/", "sub/deep/", "sub/deep/re\u{301}sume\u{301}")
        #expect(
            await result(text, in: folder)
                == SearchResult(["Résumé.txt", "my RESUME.pdf", "sub/deep/re\u{301}sume\u{301}"].sorted()))
    }

    @Test func aPackageIsAResultButItsContentsAreNot() async throws {
        let folder = try await folder(
            "Note.app/", "Note.app/Contents/", "Note.app/Contents/note", "notes/", "notes/note")
        #expect(await result("note", in: folder) == SearchResult(["Note.app", "notes", "notes/note"]))
    }

    @Test func aSymbolicLinkIsAResultButIsNotFollowed() async throws {
        let folder = try await folder("real/", "real/note")
        try await DiskFileSystem().createSymlink(at: folder.appending("note link"), target: "real")
        #expect(await result("note", in: folder) == SearchResult(["note link", "real/note"]))
    }

    @Test func hiddenItemsAndWhatIsInHiddenFoldersOnlyWhenShown() async throws {
        let folder = try await folder(".note", ".hidden/", ".hidden/note", "flagged/", "flagged/note", "note")
        let flagged = DiskFileSystem.filePath(try folder.appending("flagged"))
        try #require(chflags(flagged, UInt32(UF_HIDDEN)) == 0)
        #expect(await result("note", in: folder) == SearchResult(["note"]))
        #expect(
            await result("note", in: folder, includesHidden: true)
                == SearchResult([".hidden/note", ".note", "flagged/note", "note"]))
    }

    @Test func theEnumerationStopsAtTheLimitOfEntries() async throws {
        let folder = try await folder("n1", "n2", "f/", "f/n3", "f/n4")
        #expect(
            await result("n", in: folder, limits: SearchLimits(entries: 5))
                == SearchResult(["f/n3", "f/n4", "n1", "n2"]))
        let less = await result("n", in: folder, limits: SearchLimits(entries: 4))
        #expect(less.note == .incomplete)
        #expect(less.paths.count == 3)
        #expect(Set(less.paths).isSuperset(of: ["n1", "n2"]))
    }

    @Test func theEnumerationStopsAtTheLimitOfTime() async throws {
        let folder = try await folder("note")
        let clock = ManualClock()
        let hanging = FaultyFileSystem(LocalFS(), faults: [.delay(.list, by: .seconds(3600))])
        let search = LocalSearch(fileSystem: hanging, clock: clock, indexed: { _ in AsyncStream { $0.finish() } })
        let events = search.events(for: SearchRequest(.name("note", below: folder), includesHidden: false))
        let ticker = Task {
            while !Task.isCancelled {
                clock.advance(by: .seconds(1))
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        #expect(await SearchResult(events) == SearchResult(note: .incomplete))
        ticker.cancel()
    }

    /// Spotlight gives the real path of the folder, whatever the pane calls it.
    @Test func theRulesHoldForAFolderBehindASymbolicLink() async throws {
        let folder = try await folder(
            "real/", "real/P.app/", "real/P.app/note", "real/.h/", "real/.h/note", "real/note")
        try await DiskFileSystem().createSymlink(at: folder.appending("note link"), target: "real")
        let real = try folder.appending("real")
        let found = try ["P.app/note", ".h/note", "note"].map {
            try DiskFileSystem.path(DiskFileSystem.filePath(real) + "/" + $0)
        }
        let search = LocalSearch(fileSystem: LocalFS()) { _ in
            AsyncStream {
                $0.yield(found + [real])
                $0.finish()
            }
        }
        let request = SearchRequest(.name("note", below: try folder.appending("note link")), includesHidden: false)
        #expect(await SearchResult(search.events(for: request)).paths == [DiskFileSystem.filePath(real) + "/note"])
    }

    @Test func aPackageOfTheIndexIsAPackage() async throws {
        let app = try await folder("Note.app/").appending("Note.app")
        let search = LocalSearch(fileSystem: LocalFS()) { _ in
            AsyncStream {
                $0.yield([app])
                $0.finish()
            }
        }
        var items: [FoundItem] = []
        for await case .found(let batch) in search.events(for: SearchRequest(.tag("Red"), includesHidden: false)) {
            items += batch
        }
        #expect(items.map(\.path) == [app])
        #expect(items.first?.entry.isPackage == true)
    }

    /// The only test that asks Spotlight, and only about this folder. Whether the query ends by itself or at the limit
    /// for its first path depends on the Mac.
    @Test func whatSpotlightDoesNotIndexIsFoundInTheFolders() async throws {
        let folder = try await folder("sub/", "sub/Résumé.txt")
        #expect(await result("resume", in: folder, indexed: SpotlightQuery.paths) == SearchResult(["sub/Résumé.txt"]))
    }
}
