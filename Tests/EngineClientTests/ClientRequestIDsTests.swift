import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import EngineClient

@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Engine_ClientRequestIDs {
    private let session: ClientSession
    private let channel: ChannelDouble
    private let events = Recorder<EngineEvent>()

    init() throws {
        (session, channel) = try ChannelDouble.connect(onEvent: { [events] in events.append($0) })
    }

    @Test func repliesReachTheirCallersInAnyOrder() async throws {
        let locations = try (0..<3).map { try location("folder \($0)") }
        try await withThrowingTaskGroup(of: (Location, Reply).self) { group in
            for location in locations {
                group.addTask { [session] in (location, try await session.send(.capabilities(location))) }
            }
            var requests: [RequestMessage] = []
            for _ in locations { requests.append(try await channel.nextRequest()) }
            for message in requests.reversed() {
                guard case .capabilities(let location) = message.request else { continue }
                channel.answer(message.id, .entry(entry(location.path.components[0].display)))
            }
            for try await (location, reply) in group {
                #expect(reply == .entry(entry(location.path.components[0].display)))
            }
        }
    }

    @Test func batchesReachTheirListings() async throws {
        let (first, firstID) = try await list("first")
        let (second, secondID) = try await list("second")

        send(["a"], for: secondID)
        send(["b"], for: firstID)
        send(["c"], for: secondID)
        channel.answer(secondID, .list(batchCount: 2))
        send(["d"], for: firstID)
        channel.answer(firstID, .list(batchCount: 2))

        #expect(try await names(first) == [["b"], ["d"]])
        #expect(try await names(second) == [["a"], ["c"]])
        #expect(events.values.isEmpty)
    }

    @Test(arguments: 0...3)
    func aListingIsCompleteWhenTheReplyOvertakesBatches(batchesBeforeTheReply: Int) async throws {
        let (listing, id) = try await list("folder")
        for index in 0..<3 {
            if index == batchesBeforeTheReply { channel.answer(id, .list(batchCount: 3)) }
            send(["\(index)"], for: id)
        }
        if batchesBeforeTheReply == 3 { channel.answer(id, .list(batchCount: 3)) }

        #expect(try await names(listing) == [["0"], ["1"], ["2"]])
    }

    @Test func aListingWithoutBatchesEndsWithTheReply() async throws {
        let (listing, id) = try await list("folder")
        channel.answer(id, .list(batchCount: 0))
        #expect(try await names(listing).isEmpty)
    }

    @Test func batchesOfAnUnknownRequestAreIgnored() async throws {
        let (listing, id) = try await list("folder")
        send(["stray"], for: RequestID())
        send(["a"], for: id)
        channel.answer(RequestID(), .list(batchCount: 0))
        channel.answer(id, .list(batchCount: 1))
        send(["late"], for: id)

        #expect(try await names(listing) == [["a"]])
        #expect(events.values.isEmpty)
    }

    @Test func otherEventsGoToTheCaller() throws {
        let event = EngineEvent.certificatePinIsStale(ConnectionID())
        channel.send(event)
        #expect(events.values == [event])
    }

    // MARK: Helpers

    private func location(_ name: String) throws -> Location {
        Location(fileSystem: .local, path: try VFSPath.root.appending(name))
    }

    private func list(_ name: String) async throws -> (AsyncThrowingStream<[Entry], any Error>, RequestID) {
        let directory = try location(name)
        let listing = session.list(directory)
        let message = try await channel.nextRequest()
        #expect(message.request == .list(directory, cursor: nil))
        return (listing, message.id)
    }

    private func send(_ names: [String], for id: RequestID) {
        channel.send(.listingBatch(ListingBatch(requestID: id, entries: names.map(entry))))
    }

    private func names(_ listing: AsyncThrowingStream<[Entry], any Error>) async throws -> [[String]] {
        var batches: [[String]] = []
        for try await batch in listing { batches.append(batch.map(\.name.display)) }
        return batches
    }

    private func entry(_ name: String) -> Entry {
        Entry(name: FileName(raw: Data(name.utf8)), kind: .file, isHidden: false, backendSpecific: [:])
    }
}
