import AppCore
import Foundation
import TestSupport
import Testing
import VFS

private func itemPath(_ components: String...) throws -> VFSPath {
    try VFSPath(components: components.map(name))
}

private func entry(_ text: String, size: UInt64? = nil, isHidden: Bool = false) -> Entry {
    Entry(name: name(text), kind: .file, size: size, isHidden: isHidden, backendSpecific: [:])
}

/// Two items of one name in two folders, and one that sorts between them by its path but not by its name.
private func results() throws -> [Entry] {
    [
        entry("same", size: 1).result(at: try itemPath("z", "same")),
        entry("other", size: 2).result(at: try itemPath("m", "other")),
        entry("same", size: 4).result(at: try itemPath("a", "same")),
    ]
}

/// The streams that a model has asked for, newest last.
@MainActor private final class Streams {
    private(set) var continuations: [AsyncThrowingStream<[Entry], any Error>.Continuation] = []

    func next() -> AsyncThrowingStream<[Entry], any Error> {
        let (stream, continuation) = AsyncThrowingStream<[Entry], any Error>.makeStream()
        continuations.append(continuation)
        return stream
    }
}

@MainActor private func listing(_ model: ListingModel, from streams: Streams) {
    model.list(from: { streams.next() })
}

private func finish(
    _ continuation: AsyncThrowingStream<[Entry], any Error>.Continuation, with entries: [Entry]
) {
    continuation.yield(entries)
    continuation.finish()
}

@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
@MainActor struct Unit_App_ResultRows {
    @Test("A result is shown by its last component and knows its path")
    func names() throws {
        let item = try itemPath("a", "b")
        let result = FileName(resultAt: item)
        #expect(result.raw == Data("/a/b".utf8))
        #expect(result.display == "b")
        #expect(result.resultPath == item)
        #expect(name("b").resultPath == nil)
    }

    @Test("The root can be a result")
    func root() {
        let result = FileName(resultAt: .root)
        #expect(result.display == "/")
        #expect(result.resultPath == .root)
    }

    @Test("Bytes that are not UTF-8 survive")
    func bytes() throws {
        let raw = Data([0x66, 0xFF, 0x67])
        let item = try VFSPath(components: [name("a"), FileName(raw: raw)])
        let result = FileName(resultAt: item)
        #expect(result.raw == Data("/a/".utf8) + raw)
        #expect(result.resultPath?.components.last?.raw == raw)
    }

    @Test("No folder accepts the name of a result")
    func appending() throws {
        let result = FileName(resultAt: try itemPath("a", "b"))
        #expect(throws: VFSError.self) { try VFSPath.root.appending(result) }
    }

    @Test("A result is the same item under another name")
    func sameItem() throws {
        let original = Entry(
            name: name("b"), kind: .directory, size: 3, isHidden: true, backendSpecific: Entry.packageAttribute)
        let result = original.result(at: try itemPath("a", "b"))
        #expect(result.name == FileName(resultAt: try itemPath("a", "b")))
        #expect(result.kind == .directory && result.size == 3 && result.isHidden && result.isPackage)
    }

    @Test("Two items of one name are two rows, sorted by the shown name and selected one by one")
    func rows() async throws {
        let streams = Streams()
        let model = ListingModel(clock: ManualClock())
        let changes = model.changes
        listing(model, from: streams)
        finish(streams.continuations[0], with: try results())
        try await shownNames(changes) { $0.state == .loaded }

        let rows = model.rows
        #expect(rows.names == ["other", "same", "same"])
        #expect(
            rows.shown.map { $0.name.resultPath?.typed } == ["/m/other", "/a/same", "/z/same"])
        let one = rows.measure([FileName(resultAt: try itemPath("z", "same"))])
        #expect(one.count == 1 && one.size == 1)
    }

    @Test("A refresh reads the stream again")
    func refresh() async throws {
        let streams = Streams()
        let model = ListingModel(clock: ManualClock())
        let changes = model.changes
        listing(model, from: streams)
        finish(streams.continuations[0], with: [entry("a")])
        try await shownNames(changes) { $0.state == .loaded }

        model.refresh()
        #expect(streams.continuations.count == 2)
        finish(streams.continuations[1], with: [entry("b")])
        #expect(try await shownNames(changes) { !$0.isRefreshing && $0.rows.names != ["a"] } == ["b"])
    }

    @Test("A stream that lost a server is read again by a refresh, because it needs no connection of its own")
    func disconnected() async throws {
        let streams = Streams()
        let model = ListingModel(clock: ManualClock())
        let changes = model.changes
        listing(model, from: streams)
        streams.continuations[0].finish(throwing: VFSError.connectionLost)
        try await shownNames(changes) { $0.state == .disconnected(.failed(.connectionLost)) }

        model.refresh()
        #expect(model.state == .loading)
        #expect(streams.continuations.count == 2)
    }

    @Test("A batch of an earlier stream never appears")
    func earlierStream() async throws {
        let streams = Streams()
        let model = ListingModel(clock: ManualClock())
        let changes = model.changes
        listing(model, from: streams)
        await readerTurns()
        listing(model, from: streams)
        streams.continuations[0].yield([entry("old")])
        finish(streams.continuations[1], with: [entry("new")])
        #expect(try await shownNames(changes) { $0.state == .loaded } == ["new"])

        listing(model, from: streams)
        await readerTurns()
        model.stop()
        streams.continuations[2].yield([entry("late")])
        await readerTurns()
        #expect(model.state == .idle && model.entries.isEmpty)
    }

    @Test("Only the selected rows that are shown are measured")
    func filtered() async throws {
        let streams = Streams()
        let model = ListingModel(clock: ManualClock())
        let changes = model.changes
        model.arrangement.filter = "keep"
        listing(model, from: streams)
        finish(
            streams.continuations[0],
            with: [entry("keep", size: 1), entry("drop", size: 2), entry(".keep", size: 4, isHidden: true)])
        try await shownNames(changes) { $0.state == .loaded }

        let measured = model.rows.measure([name("keep"), name("drop"), name(".keep"), name("gone")])
        #expect(measured.count == 1)
        #expect(measured.size == 1)
    }

    @Test("A search without a row has no results, also with no entry at all")
    func noResults() {
        var condition = PaneCondition(listing: .loaded, fileSystem: .local)
        #expect(condition.paneState == .emptyFolder)
        condition.isSearch = true
        #expect(condition.paneState == .noResults)
        condition.entryCount = 2
        #expect(condition.paneState == .noResults)
        condition.visibleCount = 1
        #expect(condition.paneState == .content)
        condition.visibleCount = 0
        condition.isRefreshing = true
        #expect(condition.paneState == .refreshing)
        condition.listing = .loading
        #expect(condition.paneState == .loading)
    }

    @Test("A summary is not of a search unless told so")
    func summary() {
        #expect(!PaneSummary().isSearch)
        #expect(PaneSummary(isSearch: true).isSearch)
    }
}

/// Time for the reader and the worker of a model.
@MainActor private func readerTurns() async {
    for _ in 0..<20 {
        await Task {}.value
    }
}
