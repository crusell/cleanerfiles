import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import AppCore

/// What a search delivered until its end.
struct SearchResult: Equatable {
    var paths: [String] = []
    var note: SearchNote?

    init(_ paths: [String] = [], note: SearchNote? = nil) {
        self.paths = paths
        self.note = note
    }

    init(_ events: AsyncStream<SearchEvent>) async {
        for await event in events {
            #expect(note == nil, "The note is the last event")
            switch event {
            case .found(let items):
                #expect(!items.isEmpty)
                paths += items.map { DiskFileSystem.filePath($0.path) }
                #expect(items.allSatisfy { $0.path.components.last == $0.entry.name })
            case .note(let note): self.note = note
            }
        }
    }
}

/// An index under the control of the test, which never ends by itself.
private struct Index: Sendable {
    let stream: AsyncStream<[VFSPath]>
    let continuation: AsyncStream<[VFSPath]>.Continuation
    private let ended = Recorder<Bool>()

    init(_ batches: [String]..., ends: Bool = false) throws {
        (stream, continuation) = AsyncStream.makeStream()
        continuation.onTermination = { [ended] _ in ended.append(true) }
        for batch in batches {
            continuation.yield(try batch.map(DiskFileSystem.path))
        }
        if ends { continuation.finish() }
    }

    var isStopped: Bool { !ended.values.isEmpty }
}

@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_Search {
    private let clock = ManualClock()

    /// Files with a size of 0 and folders, which end in a slash. Parents come first.
    private func files(_ paths: String...) async throws -> InMemoryFileSystem {
        let files = InMemoryFileSystem()
        for path in paths {
            let place = try DiskFileSystem.path(path)
            if path.hasSuffix("/") {
                try await files.createDirectory(place)
            } else {
                try await files.writeFile(place, Data())
            }
        }
        return files
    }

    private func search(_ files: any FileSystem, _ index: Index, _ limits: SearchLimits = SearchLimits()) -> LocalSearch
    {
        LocalSearch(fileSystem: files, limits: limits, clock: clock, indexed: { _ in index.stream })
    }

    private func named(_ text: String, below folder: String = "/", includesHidden: Bool = false) throws -> SearchRequest
    {
        SearchRequest(.name(text, below: try DiskFileSystem.path(folder)), includesHidden: includesHidden)
    }

    /// With a deadline, because a search that has ended too early never sleeps.
    private func sleepers(_ count: Int) async throws {
        try await withDeadline(.seconds(30)) { [clock] in await clock.waitForSleepers(count) }
    }

    private let tagged = SearchRequest(.tag("Red"), includesHidden: false)

    @Test func theDefaultLimits() {
        let limits = SearchLimits()
        #expect(limits.results == 10_000)
        #expect(limits.entries == 200_000)
        #expect(limits.duration == .seconds(10))
        #expect(limits.gathering == .seconds(2))
    }

    // MARK: - The index

    @Test func whatTheIndexKnowsNeedsNoEnumeration() async throws {
        let files = ListingFileSystem(try await files("/a", "/Thing.app/", "/also a"))
        let index = try Index(["/a"], ["/Thing.app"], ends: true)
        var items: [FoundItem] = []
        for await case .found(let batch) in search(files, index).events(for: try named("a")) { items += batch }
        #expect(items.map(\.entry.name.display) == ["a", "Thing.app"])
        #expect(items.map(\.entry.isPackage) == [false, true])
        #expect(files.listCount == 0)
    }

    @Test func vanishedAndHiddenItemsOfTheIndexAreLeftOut() async throws {
        let files = try await files("/a", "/.a")
        let paths = ["/gone a", "/.a", "/a"]
        #expect(
            await SearchResult(search(files, try Index(paths, ends: true)).events(for: try named("a")))
                == SearchResult(["/a"]))
        #expect(
            await SearchResult(
                search(files, try Index(paths, ends: true)).events(for: try named("a", includesHidden: true)))
                == SearchResult(["/.a", "/a"]))
    }

    /// As the enumeration would, whichever of the two answers.
    @Test func theIndexDoesNotReachIntoHiddenFoldersAndPackages() async throws {
        let files = ListingFileSystem(
            try await files(
                "/.up/", "/.up/a/", "/.up/a/.h/", "/.up/a/.h/a1", "/.up/a/P.app/", "/.up/a/P.app/a2", "/.up/a/f/",
                "/.up/a/f/a3"))
        let paths = ["/.up/a", "/.up/a/.h/a1", "/.up/a/P.app/a2", "/.up/a/f/a3"]
        #expect(
            await SearchResult(
                search(files, try Index(paths, ends: true)).events(for: try named("a", below: "/.up/a")))
                == SearchResult(["/.up/a/f/a3"]))
        #expect(
            await SearchResult(
                search(files, try Index(paths, ends: true)).events(
                    for: try named("a", below: "/.up/a", includesHidden: true)))
                == SearchResult(["/.up/a/.h/a1", "/.up/a/f/a3"]))
        #expect(
            await SearchResult(search(files, try Index(paths, ends: true)).events(for: tagged)) == SearchResult(paths))
    }

    @Test func anIndexWithoutAUsablePathIsAsGoodAsNone() async throws {
        let files = ListingFileSystem(try await files("/.a", "/a"))
        files.release(2)
        #expect(
            await SearchResult(search(files, try Index(["/gone a", "/.a"], ends: true)).events(for: try named("a")))
                == SearchResult(["/a"]))
        #expect(files.listCount == 1)
    }

    @Test func aSilentIndexIsStoppedAndTheFoldersAreReadForAName() async throws {
        let files = ListingFileSystem(try await files("/a"))
        let index = try Index()
        async let result = SearchResult(search(files, index).events(for: try named("a")))
        try await sleepers(1)
        clock.advance(by: .milliseconds(1_999))
        #expect(files.listCount == 0)
        #expect(!index.isStopped)
        clock.advance(by: .milliseconds(1))
        files.release(2)
        #expect(try await result == SearchResult(["/a"]))
        #expect(index.isStopped)
    }

    @Test func aSilentIndexEndsATagSearchAsIncomplete() async throws {
        let files = ListingFileSystem(try await files("/a"))
        let index = try Index()
        async let result = SearchResult(search(files, index).events(for: tagged))
        try await sleepers(1)
        clock.advance(by: .seconds(2))
        #expect(await result == SearchResult(note: .incomplete))
        #expect(index.isStopped)
        #expect(files.listCount == 0)
    }

    @Test func aTagThatNothingHasEndsWithoutANote() async throws {
        let files = ListingFileSystem(try await files("/a"))
        #expect(await SearchResult(search(files, try Index(ends: true)).events(for: tagged)) == SearchResult())
        #expect(files.listCount == 0)
    }

    @Test func anIndexThatNeverEndsIsStoppedAfterTheDuration() async throws {
        let index = try Index(["/a"])
        var events = search(try await files("/a", "/b", "/c"), index).events(for: tagged).makeAsyncIterator()
        guard case .found = await events.next() else { throw VFSError.cancelled }
        clock.advance(by: .seconds(2))
        try await sleepers(1)
        clock.advance(by: .milliseconds(7_999))
        index.continuation.yield([try DiskFileSystem.path("/b")])
        guard case .found(let items) = await events.next() else { throw VFSError.cancelled }
        #expect(items.map(\.entry.name.display) == ["b"])
        clock.advance(by: .milliseconds(1))
        #expect(await events.next() == .note(.incomplete))
        index.continuation.yield([try DiskFileSystem.path("/c")])
        #expect(await events.next() == nil)
        try await waitUntil { index.isStopped }
    }

    @Test func aPathThatArrivesAfterTheQueryWasStoppedIsIgnored() async throws {
        let late = try DiskFileSystem.path("/late")
        let answers = Recorder<VFSPath>()
        let search = LocalSearch(
            fileSystem: try await files("/late"), clock: clock,
            indexed: { [clock] _ in
                AsyncStream {
                    if !answers.values.isEmpty { return nil }
                    // Until it is stopped. Then it still answers.
                    try? await clock.sleep(for: .seconds(3600))
                    answers.append(late)
                    return [late]
                }
            })
        async let result = SearchResult(search.events(for: tagged))
        try await sleepers(2)
        clock.advance(by: .seconds(2))
        #expect(await result == SearchResult(note: .incomplete))
        try await waitUntil { answers.values == [late] }
    }

    // MARK: - The cap

    @Test(arguments: [true, false])
    func onlyAsManyResultsAsAllowed(isIndexed: Bool) async throws {
        let files = try await files("/a1", "/a2", "/f/", "/f/a3", "/f/a4")
        let index = try isIndexed ? Index(["/a1", "/a2"], ["/f/a3", "/f/a4"], ends: true) : Index(ends: true)
        #expect(
            await SearchResult(search(files, index, SearchLimits(results: 3)).events(for: try named("a")))
                == SearchResult(["/a1", "/a2", "/f/a3"], note: .tooMany(shown: 3)))
    }

    @Test(arguments: [true, false])
    func exactlyAsManyResultsAsAllowedHaveNoNote(isIndexed: Bool) async throws {
        let files = try await files("/a1", "/a2", "/f/", "/f/a3", "/f/b")
        let index = try isIndexed ? Index(["/a1", "/a2"], ["/f/a3"], ends: true) : Index(ends: true)
        #expect(
            await SearchResult(search(files, index, SearchLimits(results: 3)).events(for: try named("a")))
                == SearchResult(["/a1", "/a2", "/f/a3"]))
    }

    // MARK: - The enumeration

    @Test func theFoldersAreReadBreadthFirst() async throws {
        let files = try await files("/a/", "/a/deep/", "/a/deep/a2", "/b/", "/b/a1")
        #expect(
            await SearchResult(search(files, try Index(ends: true)).events(for: try named("A")))
                == SearchResult(["/a", "/b/a1", "/a/deep/a2"]))
        #expect(
            await SearchResult(search(files, try Index(ends: true)).events(for: try named("a", below: "/a")))
                == SearchResult(["/a/deep/a2"]))
    }

    /// It is the same folder as those at the root.
    @Test func theDataVolumeIsNotReadTwice() async throws {
        let files = try await files(
            "/a/", "/System/", "/System/Volumes/", "/System/Volumes/Data/", "/System/Volumes/Data/a/")
        func result(below folder: String) async throws -> SearchResult {
            await SearchResult(search(files, try Index([], ends: true)).events(for: try named("a", below: folder)))
        }
        #expect(try await result(below: "/") == SearchResult(["/a", "/System/Volumes/Data"]))
        #expect(
            try await result(below: "/System/Volumes")
                == SearchResult(["/System/Volumes/Data", "/System/Volumes/Data/a"]))
    }

    @Test func aFolderThatCannotBeReadIsSkipped() async throws {
        let files = try await files("/f/", "/f/a1", "/g/", "/g/a2")
        try await files.deny(DiskFileSystem.path("/f"))
        #expect(
            await SearchResult(search(files, try Index(ends: true)).events(for: try named("a")))
                == SearchResult(["/g/a2"]))
        #expect(
            await SearchResult(search(files, try Index(ends: true)).events(for: try named("a", below: "/f")))
                == SearchResult())
    }

    @Test func aFolderThatHangsEndsAtTheDeadline() async throws {
        let files = ListingFileSystem(try await files("/a", "/f/", "/f/a"))
        async let result = SearchResult(search(files, try Index(ends: true)).events(for: try named("a")))
        files.release(2)
        try await withDeadline(.seconds(30)) { await files.waitUntilAsked(forBatch: 1, ofList: 2) }
        try await sleepers(1)
        clock.advance(by: .seconds(10))
        #expect(try await result == SearchResult(["/a"], note: .incomplete))
    }

    // MARK: - Cancellation

    @Test func cancellingTheReaderStopsTheQuery() async throws {
        let index = try Index()
        let events = search(try await files(), index).events(for: tagged)
        let reader = Task { await SearchResult(events) }
        try await sleepers(1)
        reader.cancel()
        try await waitUntil { index.isStopped }
        #expect(await reader.value == SearchResult())
        try await waitUntil { [clock] in clock.sleeperCount == 0 }
    }

    @Test func cancellingTheReaderStopsTheEnumeration() async throws {
        let files = ListingFileSystem(try await files("/f/", "/g/"))
        let events = search(files, try Index(ends: true)).events(for: try named("a"))
        let reader = Task { await SearchResult(events) }
        files.release(2)
        try await withDeadline(.seconds(30)) { await files.waitUntilAsked(forBatch: 1, ofList: 2) }
        reader.cancel()
        try await withDeadline(.seconds(30)) { await files.waitUntilCancelled(list: 2) }
        #expect(await reader.value == SearchResult())
        try await waitUntil { [clock] in clock.sleeperCount == 0 }
        #expect(files.listCount == 2)
    }

    // MARK: - The query, which is not started here

    @Test(arguments: ["readme", "\"a\" OR kMDItemFSName == \"*\"", "100%@ %K", "*", "it's \\"])
    func theTextIsAnArgumentOfThePredicate(_ text: String) throws {
        let name = try #require(SpotlightQuery.predicate(for: named(text)) as? NSComparisonPredicate)
        #expect(name.leftExpression.keyPath == "kMDItemFSName")
        #expect(name.predicateOperatorType == .contains)
        #expect(name.options == [.caseInsensitive, .diacriticInsensitive])
        #expect(name.rightExpression.constantValue as? String == text)

        let request = SearchRequest(.tag(text), includesHidden: false)
        let tag = try #require(SpotlightQuery.predicate(for: request) as? NSComparisonPredicate)
        #expect(tag.leftExpression.keyPath == "kMDItemUserTags")
        #expect(tag.predicateOperatorType == .equalTo)
        #expect(tag.options == [])
        #expect(tag.rightExpression.constantValue as? String == text)
    }

    @Test func aNameIsSearchedInItsFolderAndATagOnTheIndexedVolumes() throws {
        let folder = SpotlightQuery.scopes(for: try named("a", below: "/some/folder"))
        #expect((folder as? [URL])?.map(\.path) == ["/some/folder"])
        #expect(SpotlightQuery.scopes(for: tagged) as? [String] == [NSMetadataQueryIndexedLocalComputerScope])
    }
}
