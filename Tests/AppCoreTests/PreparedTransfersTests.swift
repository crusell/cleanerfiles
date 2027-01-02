import ConnectionStore
import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import AppCore

/// The app with its two folders /left and /right, a store in a temporary folder and an engine that waits for answers.
@MainActor private final class Journey {
    let engine = JobEngineDouble()
    let files = InMemoryFileSystem(id: .local)
    let transfers: TransferQueueModel
    let folder: URL
    let window: WindowID = UUID()
    private(set) var prepared: PreparedTransfersModel

    init() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "cfm-prepared-\(UUID().uuidString)")
        for folder in ["left", "right", "third"] { try await files.createDirectory(location(folder).path) }
        for file in ["a", "b", "c", "d", "e"] { try await files.writeFile(location("left", file).path, Data()) }
        transfers = TransferQueueModel(engine: engine.engine)
        prepared = PreparedTransfersModel(transfers: transfers, store: nil)
        try await restart()
    }

    /// A new app on the same files.
    func restart(
        connections: Set<ConnectionID>? = [], connected: Set<ConnectionID> = [],
        asked: Recorder<FileSystemID>? = nil
    ) async throws {
        prepared = PreparedTransfersModel(
            transfers: transfers, store: TransferListStore(directory: folder),
            fileSystem: { [files] in
                asked?.append($0)
                return $0 == .local ? files : nil
            }, savedConnections: { connections },
            isConnected: { $0.connectionID.map(connected.contains) ?? true })
        prepared.isOneVolume = { _, _ in true }
        await prepared.saved()
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    var specs: [JobSpec] { engine.requests.compactMap { if case .submit(let spec) = $0 { spec } else { nil } } }

    /// Presses Go, and the engine answers each submit in turn: nil takes the job.
    func go(_ answers: VFSError?...) async throws {
        let going = Task { await prepared.go(from: window) }
        for answer in answers {
            let call = try await engine.nextSubmit()
            if let answer { call.fail(answer) } else { call.reply(.jobID(UUID())) }
        }
        let listing = Task {
            while !Task.isCancelled { try await engine.next(.listJobs).reply(.jobs([])) }
        }
        await going.value
        listing.cancel()
    }
}

@MainActor private func withJourney(_ body: (Journey) async throws -> Void) async throws {
    let journey = try await Journey()
    defer { journey.remove() }
    try await body(journey)
}

@MainActor private func window(_ journey: Journey) async throws -> WindowModel {
    let model = WindowModel(
        first: PaneModel(tab: TabModel(location: try location("left"))),
        second: PaneModel(tab: TabModel(location: try location("right"))), transfers: journey.transfers)
    model.prepared = journey.prepared
    let tab = model.panes.first.currentTab
    let changes = tab.listing.changes
    tab.listing.list(tab.location.path, on: journey.files)
    try await shownNames(changes) { $0.state == .loaded }
    return model
}

private func entry(
    _ operation: PreparedTransfer.Operation, _ file: String, to folder: String, in fileSystem: FileSystemID = .local
) throws -> PreparedTransfer {
    PreparedTransfer(
        operation: operation, source: try location("left", file), destination: try location(folder, in: fileSystem))
}

private func sources(_ names: String...) throws -> [SourceRef] {
    try names.map { SourceRef(location: try location("left", $0)) }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_PreparedTransfers {
    // MARK: - Collecting

    @Test func preparingSubmitsNothingAndKeepsAnEntryOnce() async throws {
        try await withJourney { journey in
            let prepared = journey.prepared
            let (a, b) = (try location("left", "a"), try location("left", "b"))
            prepared.add(.copy, [a, b], to: try location("right"))
            prepared.add(.copy, [b, a], to: try location("right"))
            #expect(prepared.entries == [try entry(.copy, "a", to: "right"), try entry(.copy, "b", to: "right")])
            // Another operation or folder is another entry.
            prepared.add(.move, [a], to: try location("right"))
            prepared.add(.copy, [a], to: try location("third"))
            #expect(prepared.entries.count == 4 && prepared.groups.count == 3)
            try await journey.engine.settle()
            #expect(journey.engine.requests.isEmpty)
        }
    }

    @Test func aGroupCanChangeItsOperationAndItsFolder() async throws {
        try await withJourney { journey in
            let prepared = journey.prepared
            prepared.add(.copy, [try location("left", "a"), try location("left", "b")], to: try location("right"))
            prepared.add(.move, [try location("left", "a")], to: try location("right"))
            prepared.setOperation(.move, of: try #require(prepared.groups.first).id)
            #expect(prepared.entries == [try entry(.move, "a", to: "right"), try entry(.move, "b", to: "right")])
            prepared.setDestination(try location("third"), of: try #require(prepared.groups.first).id)
            #expect(prepared.entries == [try entry(.move, "a", to: "third"), try entry(.move, "b", to: "third")])
            prepared.remove([try entry(.move, "a", to: "third")])
            #expect(prepared.entries == [try entry(.move, "b", to: "third")])
        }
    }

    // MARK: - Go

    @Test func goMakesOneJobForEachOperationAndFolder() async throws {
        try await withJourney { journey in
            let prepared = journey.prepared
            let (a, b, c) = (try location("left", "a"), try location("left", "b"), try location("left", "c"))
            let (d, e) = (try location("left", "d"), try location("left", "e"))
            prepared.add(.copy, [a], to: try location("right"))
            prepared.add(.move, [b], to: try location("right"))
            prepared.add(.copy, [d], to: try location("third"))
            prepared.add(.copy, [c], to: try location("right"))
            prepared.add(.move, [e], to: try location("third"))
            prepared.add(.copy, [a], to: try location("fourth"))
            prepared.policy = .overwriteIfNewer
            try await journey.go(nil, nil, nil, nil, nil)
            let expected: [JobSpec.Operation] = [
                .copy(sources: try sources("a", "c"), destinationDirectory: try location("right")),
                .move(sources: try sources("b"), destinationDirectory: try location("right")),
                .copy(sources: try sources("d"), destinationDirectory: try location("third")),
                .move(sources: try sources("e"), destinationDirectory: try location("third")),
                .copy(sources: try sources("a"), destinationDirectory: try location("fourth")),
            ]
            #expect(journey.specs == expected.map { JobSpec(operation: $0, conflictPolicy: .overwriteIfNewer) })
            #expect(prepared.entries.isEmpty && prepared.reasons.isEmpty)
        }
    }

    @Test(arguments: PreparedTransfers.Policy.allCases)
    func thePolicyIsThatOfTheJobs(policy: PreparedTransfers.Policy) async throws {
        try await withJourney { journey in
            journey.prepared.add(.copy, [try location("left", "a")], to: try location("right"))
            journey.prepared.policy = policy
            try await journey.go(nil)
            #expect(journey.specs.map(\.conflictPolicy.rawValue) == [policy.rawValue])
        }
    }

    /// So that the window can undo its moves.
    @Test func theJobsAreThoseOfTheWindow() async throws {
        try await withJourney { journey in
            journey.prepared.add(.move, [try location("left", "a")], to: try location("right"))
            let going = Task { await journey.prepared.go(from: journey.window) }
            let id = UUID()
            try await journey.engine.nextSubmit().reply(.jobID(id))
            await going.value
            #expect(journey.transfers.origin(of: id) == journey.window)
        }
    }

    @Test func whatCannotStartStaysWithItsReason() async throws {
        try await withJourney { journey in
            let (known, deleted) = (ConnectionID(), ConnectionID())
            try await journey.restart(connections: [known], connected: [known])
            let prepared = journey.prepared
            let gone = try entry(.copy, "gone", to: "right")
            let noConnection = try entry(.copy, "a", to: "w", in: .connection(deleted))
            let noSource = PreparedTransfer(
                operation: .copy, source: try location("x", in: .connection(deleted)),
                destination: try location("right"))
            for entry in [
                gone, try entry(.copy, "a", to: "right"), noConnection,
                try entry(.copy, "b", to: "w", in: .connection(known)), noSource,
            ] { prepared.add(entry.operation, [entry.source], to: entry.destination) }
            try await journey.go(nil, nil)
            #expect(
                journey.specs.map(\.operation) == [
                    .copy(sources: try sources("a"), destinationDirectory: try location("right")),
                    .copy(sources: try sources("b"), destinationDirectory: try location("w", in: .connection(known))),
                ])
            #expect(prepared.entries == [gone, noConnection, noSource])
            #expect(
                prepared.reasons == [
                    gone: .sourceIsMissing, noConnection: .connectionWasDeleted, noSource: .connectionWasDeleted,
                ])

            // It is looked at again.
            try await journey.files.writeFile(gone.source.path, Data())
            try await journey.go(nil)
            #expect(prepared.entries == [noConnection, noSource])
        }
    }

    /// Nobody asks the engine about a folder on it either, because the engine would connect for that.
    @Test(arguments: [true, false])
    func aServerHasToBeConnected(isSaved: Bool) async throws {
        try await withJourney { journey in
            let server = ConnectionID()
            let asked = Recorder<FileSystemID>()
            func restart(connected: Set<ConnectionID>) async throws {
                try await journey.restart(
                    connections: isSaved ? [server] : nil, connected: connected, asked: asked)
            }
            try await restart(connected: [])
            let there = try entry(.copy, "a", to: "w", in: .connection(server))
            let back = PreparedTransfer(
                operation: .copy, source: try location("x", in: .connection(server)),
                destination: try location("right"))
            for entry in [there, back] { journey.prepared.add(entry.operation, [entry.source], to: entry.destination) }
            try await journey.go()
            #expect(journey.prepared.reasons == [there: .notConnected, back: .notConnected])
            #expect(!asked.values.contains(.connection(server)))

            // They are still there in the next run of the app.
            await journey.prepared.saved()
            try await restart(connected: [server])
            try await journey.go(nil, nil)
            #expect(journey.prepared.entries.isEmpty)
        }
    }

    /// One that was opened without being saved is no deleted one.
    @Test func aConnectionThatIsNotSavedCounts() async throws {
        try await withJourney { journey in
            let server = ConnectionID()
            try await journey.restart(connections: [], connected: [server])
            journey.prepared.add(.copy, [try location("left", "a")], to: try location("w", in: .connection(server)))
            try await journey.go(nil)
            #expect(journey.prepared.entries.isEmpty)
        }
    }

    @Test func aMoveToOrFromAServerStaysAndOneInsideItStarts() async throws {
        try await withJourney { journey in
            let (one, two) = (ConnectionID(), ConnectionID())
            try await journey.restart(connections: [one, two], connected: [one, two])
            let asked = Recorder<[VFSPath]>()
            journey.prepared.isOneVolume = { items, _ in
                asked.append(items)
                return true
            }
            func move(_ from: FileSystemID, _ to: FileSystemID) throws -> PreparedTransfer {
                PreparedTransfer(
                    operation: .move, source: try location("left", "a", in: from),
                    destination: try location("w", in: to))
            }
            let (first, second) = (FileSystemID.connection(one), FileSystemID.connection(two))
            let refused = [try move(.local, first), try move(first, .local), try move(first, second)]
            for entry in refused { journey.prepared.add([entry]) }
            try await journey.go()
            #expect(journey.prepared.reasons == Dictionary(uniqueKeysWithValues: refused.map { ($0, .needsOneVolume) }))
            journey.prepared.remove(Set(refused))

            journey.prepared.add([try move(second, second)])
            try await journey.go(nil)
            #expect(journey.prepared.entries.isEmpty && asked.values.isEmpty)
        }
    }

    @Test func aMoveBetweenVolumesStays() async throws {
        try await withJourney { journey in
            let prepared = journey.prepared
            let right = try location("right").path
            prepared.isOneVolume = { _, folder in folder == right }
            for (file, folder) in [("a", "right"), ("b", "third"), ("c", "nowhere")] {
                prepared.add(.move, [try location("left", file)], to: try location(folder))
            }
            prepared.add(.copy, [try location("left", "d")], to: try location("third"))
            try await journey.go(nil, nil)
            #expect(
                prepared.reasons == [
                    try entry(.move, "b", to: "third"): .needsOneVolume,
                    try entry(.move, "c", to: "nowhere"): .destinationIsMissing,
                ])
            #expect(journey.specs.count == 2 && prepared.entries.count == 2)
        }
    }

    /// Of two items on different volumes only one can stay.
    @Test func aGroupOfMovesCanStartInPart() async throws {
        try await withJourney { journey in
            let b = try location("left", "b").path
            journey.prepared.isOneVolume = { items, _ in !items.contains(b) }
            journey.prepared.add(
                .move, [try location("left", "a"), try location("left", "b")], to: try location("right"))
            try await journey.go(nil)
            #expect(journey.prepared.reasons == [try entry(.move, "b", to: "right"): .needsOneVolume])
        }
    }

    /// One would replace the other without a question.
    @Test(arguments: PreparedTransfers.Policy.allCases)
    func twoItemsOfOneNameDoNotReplaceEachOther(policy: PreparedTransfers.Policy) async throws {
        try await withJourney { journey in
            let other = try location("third", "A")
            try await journey.files.writeFile(other.path, Data())
            let prepared = journey.prepared
            prepared.add(.copy, [try location("left", "a"), try location("left", "b")], to: try location("right"))
            prepared.add(.move, [other], to: try location("right"))
            prepared.policy = policy
            let replaces = [.overwrite, .overwriteIfNewer].contains(policy)
            if replaces { try await journey.go(nil) } else { try await journey.go(nil, nil) }
            #expect(prepared.reasons.count == (replaces ? 2 : 0) && prepared.entries.count == prepared.reasons.count)
            #expect(prepared.reasons.values.allSatisfy { $0 == .nameIsTaken })
        }
    }

    /// The jobs run at the same time, and a move takes the file away from a copy.
    @Test func aMoveWaitsForWhatNeedsItsItem() async throws {
        try await withJourney { journey in
            let prepared = journey.prepared
            let (a, b, left) = (try location("left", "a"), try location("left", "b"), try location("left"))
            prepared.add(.move, [a, b], to: try location("right"))
            prepared.add(.copy, [a], to: try location("third"))
            prepared.add(.move, [left], to: try location("third"))
            try await journey.go(nil, nil)
            #expect(
                journey.specs.map(\.operation) == [
                    .move(sources: try sources("b"), destinationDirectory: try location("right")),
                    .copy(sources: try sources("a"), destinationDirectory: try location("third")),
                ])
            #expect(prepared.entries.map(\.source) == [a, left])
            #expect(prepared.reasons.values.allSatisfy { $0 == .waitsForAnother } && prepared.reasons.count == 2)
            // The last one is free now, and then it is the folder that holds the other one.
            prepared.remove([try entry(.move, "a", to: "right")])
            try await journey.go(nil)
            #expect(prepared.entries.isEmpty)
        }
    }

    /// Also a copy that stays keeps its file, and a folder stays while something is on its way into it.
    @Test func aMoveWaitsForACopyThatStaysAndForWhatGoesIntoIt() async throws {
        try await withJourney { journey in
            let prepared = journey.prepared
            let other = try location("third", "a")
            try await journey.files.writeFile(other.path, Data())
            prepared.add(.copy, [try location("left", "a"), other], to: try location("right"))
            prepared.add(.move, [try location("left", "a")], to: try location("fourth"))
            prepared.policy = .overwrite
            try await journey.go()
            let held = try entry(.move, "a", to: "fourth")
            #expect(prepared.entries.count == 3 && prepared.reasons[held] == .waitsForAnother)

            prepared.remove(Set(prepared.entries))
            prepared.add(.move, [try location("left")], to: try location("third"))
            prepared.add(.copy, [other], to: try location("left"))
            try await journey.go(nil)
            #expect(prepared.entries.map(\.operation) == [.move])
            #expect(Array(prepared.reasons.values) == [.waitsForAnother])
        }
    }

    /// The user can choose another destination for the copy, as long as its file is there.
    @Test func aMoveWaitsForACopyWithoutItsConnection() async throws {
        try await withJourney { journey in
            try await journey.restart(connections: [])
            let copy = try entry(.copy, "a", to: "w", in: .connection(ConnectionID()))
            let move = try entry(.move, "a", to: "right")
            for entry in [copy, move] { journey.prepared.add(entry.operation, [entry.source], to: entry.destination) }
            try await journey.go()
            #expect(journey.prepared.reasons == [copy: .connectionWasDeleted, move: .waitsForAnother])
        }
    }

    /// With Replace, the file that another entry still has to read would be lost.
    @Test(arguments: [PreparedTransfer.Operation.move, .copy])
    func nothingReplacesWhatAnotherOneReads(operation: PreparedTransfer.Operation) async throws {
        try await withJourney { journey in
            let prepared = journey.prepared
            let other = try location("third", "A")
            try await journey.files.writeFile(other.path, Data())
            prepared.add(.copy, [other], to: try location("left"))
            prepared.add(operation, [try location("left", "a")], to: try location("right"))
            prepared.policy = .overwrite
            try await journey.go(nil)
            let (first, right) = (try sources("a"), try location("right"))
            #expect(
                journey.specs.map(\.operation) == [
                    operation == .copy
                        ? .copy(sources: first, destinationDirectory: right)
                        : .move(sources: first, destinationDirectory: right)
                ])
            #expect(prepared.entries.map(\.source) == [other])
            #expect(Array(prepared.reasons.values) == [.waitsForAnother])
            try await journey.go(nil)
            #expect(prepared.entries.isEmpty)
        }
    }

    /// Both would write what the folder has under that name.
    @Test func aFolderGoesBeforeWhatGoesIntoIt() async throws {
        try await withJourney { journey in
            let prepared = journey.prepared
            let folder = try location("left", "D")
            try await journey.files.createDirectory(folder.path)
            prepared.add(.copy, [try location("left", "a")], to: try location("right", "D"))
            prepared.add(.copy, [folder], to: try location("right"))
            prepared.policy = .overwriteIfNewer
            try await journey.go(nil)
            #expect(prepared.entries.map(\.source) == [try location("left", "a")])
            #expect(Array(prepared.reasons.values) == [.waitsForAnother])
        }
    }

    @Test func whatIsAddedDuringTheLookIsForTheNextGo() async throws {
        try await withJourney { journey in
            let prepared = journey.prepared
            let (a, b) = (try location("left", "a"), try location("left", "b"))
            let (right, third) = (try location("right"), try location("third"))
            prepared.add(.move, [a], to: right)
            prepared.isOneVolume = { _, _ in
                await MainActor.run { prepared.add(.copy, [b], to: third) }
                return true
            }
            try await journey.go(nil)
            #expect(journey.specs.count == 1)
            #expect(prepared.entries == [try entry(.copy, "b", to: "third")])
        }
    }

    @Test func aChoiceToReplaceIsForOneList() async throws {
        try await withJourney { journey in
            journey.prepared.add(.copy, [try location("left", "a")], to: try location("right"))
            journey.prepared.policy = .overwrite
            try await journey.go(nil)
            #expect(journey.prepared.policy == .ask)
        }
    }

    @Test func whatTheEngineDoesNotTakeStays() async throws {
        try await withJourney { journey in
            let prepared = journey.prepared
            prepared.add(.copy, [try location("left", "a")], to: try location("right"))
            prepared.add(.copy, [try location("left", "b")], to: try location("third"))
            try await journey.go(.timedOut, nil)
            #expect(prepared.entries == [try entry(.copy, "a", to: "right")])
            #expect(prepared.reasons == [try entry(.copy, "a", to: "right"): .notAccepted(.timedOut)])
            try await journey.go(nil)
            #expect(prepared.entries.isEmpty && prepared.reasons.isEmpty)
        }
    }

    @Test func goTwiceSubmitsOnce() async throws {
        try await withJourney { journey in
            let prepared = journey.prepared
            prepared.add(.copy, [try location("left", "a")], to: try location("right"))
            let first = Task { await prepared.go(from: journey.window) }
            let second = Task { await prepared.go(from: UUID()) }
            let call = try await journey.engine.nextSubmit()
            #expect(prepared.isStarting)
            // Collecting goes on meanwhile, and is for the next Go.
            prepared.add(.copy, [try location("left", "b")], to: try location("right"))
            await prepared.go(from: journey.window)
            call.reply(.jobID(UUID()))
            await first.value
            await second.value
            try await journey.engine.settle()
            #expect(journey.specs.count == 1 && !prepared.isStarting)
            #expect(prepared.entries == [try entry(.copy, "b", to: "right")])
        }
    }

    @Test func whatIsRemovedDuringTheLookIsNotStarted() async throws {
        try await withJourney { journey in
            let prepared = journey.prepared
            for file in ["a", "b"] { prepared.add(.move, [try location("left", file)], to: try location("right")) }
            let removed = try entry(.move, "a", to: "right")
            prepared.isOneVolume = { _, _ in
                await MainActor.run { prepared.remove([removed]) }
                return true
            }
            try await journey.go(nil)
            #expect(
                journey.specs.map(\.operation) == [
                    .move(sources: try sources("b"), destinationDirectory: try location("right"))
                ])
        }
    }

    @Test func whatIsRemovedDuringASubmitIsNotStarted() async throws {
        try await withJourney { journey in
            let prepared = journey.prepared
            for folder in ["right", "third"] {
                prepared.add(.copy, [try location("left", "a"), try location("left", "b")], to: try location(folder))
            }
            prepared.add(.copy, [try location("left", "c")], to: try location("fourth"))
            let going = Task { await prepared.go(from: journey.window) }
            let call = try await journey.engine.nextSubmit()
            prepared.policy = .skip
            prepared.remove([try entry(.copy, "a", to: "third"), try entry(.copy, "c", to: "fourth")])
            call.reply(.jobID(UUID()))
            try await journey.engine.nextSubmit().reply(.jobID(UUID()))
            await going.value
            try await journey.engine.settle()
            #expect(
                journey.specs == [
                    JobSpec(
                        operation: .copy(
                            sources: try sources("a", "b"), destinationDirectory: try location("right")),
                        conflictPolicy: .ask),
                    JobSpec(
                        operation: .copy(sources: try sources("b"), destinationDirectory: try location("third")),
                        conflictPolicy: .ask),
                ])
        }
    }

    // MARK: - The file

    @Test func whatIsPreparedIsThereAfterARestart() async throws {
        try await withJourney { journey in
            journey.prepared.add(.copy, [try location("left", "a")], to: try location("right"))
            journey.prepared.policy = .skip
            await journey.prepared.saved()
            try await journey.restart()
            #expect(journey.prepared.entries == [try entry(.copy, "a", to: "right")])
            #expect(journey.prepared.policy == .skip && journey.prepared.problem == nil)
            try await journey.go(nil)
            await journey.prepared.saved()
            try await journey.restart()
            #expect(journey.prepared.entries.isEmpty)
        }
    }

    /// The first key press can be faster than the disk.
    @Test func whatIsPreparedBeforeTheFileWasReadIsAdded() async throws {
        try await withJourney { journey in
            journey.prepared.add(.copy, [try location("left", "a")], to: try location("right"))
            await journey.prepared.saved()
            let next = PreparedTransfersModel(
                transfers: journey.transfers, store: TransferListStore(directory: journey.folder))
            next.add(.copy, [try location("left", "b"), try location("left", "a")], to: try location("right"))
            await next.saved()
            #expect(next.entries == [try entry(.copy, "a", to: "right"), try entry(.copy, "b", to: "right")])
            try await journey.restart()
            #expect(journey.prepared.entries.count == 2)

            // Also when there is no file yet.
            journey.remove()
            let first = PreparedTransfersModel(
                transfers: journey.transfers, store: TransferListStore(directory: journey.folder))
            first.add(.copy, [try location("left", "c")], to: try location("right"))
            await first.saved()
            try await journey.restart()
            #expect(journey.prepared.entries == [try entry(.copy, "c", to: "right")])
        }
    }

    @Test func aProblemWithTheFileIsReported() async throws {
        try await withJourney { journey in
            let file = journey.folder.appending(path: "transfer-lists.json")
            try FileManager.default.createDirectory(at: journey.folder, withIntermediateDirectories: true)
            try Data("{".utf8).write(to: file)
            try await journey.restart()
            #expect(journey.prepared.problem == .damaged(setAsideAs: "transfer-lists damaged.json"))
            journey.prepared.dismissProblem()
            #expect(journey.prepared.problem == nil)

            let newer = Data(#"{"schemaVersion":9,"content":{}}"#.utf8)
            try newer.write(to: file)
            try await journey.restart()
            #expect(journey.prepared.problem == .newerVersion)
            journey.prepared.add(.copy, [try location("left", "a")], to: try location("right"))
            await journey.prepared.saved()
            #expect(try Data(contentsOf: file) == newer)
        }
    }

    @Test func aSaveThatFailsIsReportedUntilOneSucceeds() async throws {
        try await withJourney { journey in
            // A file where the folder should be.
            try Data().write(to: journey.folder)
            journey.prepared.add(.copy, [try location("left", "a")], to: try location("right"))
            await journey.prepared.saved()
            #expect(journey.prepared.problem == .notSaved && journey.prepared.entries.count == 1)
            try FileManager.default.removeItem(at: journey.folder)
            journey.prepared.add(.copy, [try location("left", "b")], to: try location("right"))
            await journey.prepared.saved()
            #expect(journey.prepared.problem == nil)
        }
    }

    // MARK: - Commands

    @Test func theCommandsPrepareWhatIsSelectedAndShowThePanel() async throws {
        try await withJourney { journey in
            let window = try await window(journey)
            #expect(window.state(of: .prepareCopyToOtherPane) == .disabled(.nothingSelected))
            #expect(window.state(of: .startPreparedTransfers) == .disabled(.nothingPrepared))
            window.panes.first.currentTab.selection = Selection(names: [name("a"), name("b")])
            #expect(window.state(of: .prepareMoveToOtherPane) == .enabled)
            window.perform(.prepareCopyToOtherPane)
            window.perform(.prepareMoveToOtherPane)
            #expect(
                journey.prepared.entries == [
                    try entry(.copy, "a", to: "right"), try entry(.copy, "b", to: "right"),
                    try entry(.move, "a", to: "right"), try entry(.move, "b", to: "right"),
                ])
            #expect(window.bottomPanel.tab == .transfers && !window.bottomPanelHasFocus)
            #expect(window.state(of: .startPreparedTransfers) == .enabled)
            try await journey.engine.settle()
            #expect(journey.engine.requests.isEmpty)
        }
    }

    @Test func startShowsThePanelOnlyIfSomethingStays() async throws {
        try await withJourney { journey in
            let window = try await window(journey)
            journey.prepared.add(.copy, [try location("left", "a")], to: try location("right"))
            window.perform(.startPreparedTransfers)
            let id = UUID()
            try await journey.engine.nextSubmit().reply(.jobID(id))
            try await until { !journey.prepared.isStarting }
            #expect(window.bottomPanel.tab == nil && journey.transfers.origin(of: id) == window.id)

            journey.prepared.add(.copy, [try location("left", "gone")], to: try location("right"))
            window.perform(.startPreparedTransfers)
            try await until { window.bottomPanel.tab == .transfers }
            #expect(journey.prepared.reasons.count == 1)
        }
    }

    /// ⌘⌫ would move the files themselves to the Trash.
    @Test func moveToTrashIsNotForThePreparedList() async throws {
        try await withJourney { journey in
            let window = try await window(journey)
            window.panes.first.currentTab.selection = Selection(names: [name("a")])
            #expect(window.menuState(of: .trashOrDelete) == .enabled)
            window.preparedListHasFocus = true
            for command in [Command.trashOrDelete, .deleteImmediately] {
                #expect(window.menuState(of: command) == .disabled(.keyIsInUse))
            }
            // The files have the keyboard, whatever the panel last said.
            window.keyFocus = .fileView
            #expect(window.menuState(of: .trashOrDelete) == .enabled)
        }
    }

    @Test func aFolderOnAServerCanBePrepared() async throws {
        try await withJourney { journey in
            let window = try await window(journey)
            window.panes.first.currentTab.selection = Selection(names: [name("a")])
            let server = FileSystemID.connection(UUID())
            window.panes.second.currentTab.navigate(to: try location("w", in: server))
            window.perform(.prepareCopyToOtherPane)
            #expect(journey.prepared.entries == [try entry(.copy, "a", to: "w", in: server)])
        }
    }

    @Test func allWindowsShareThem() throws {
        let files = InMemoryFileSystem(id: .local)
        let transfers = TransferQueueModel(engine: JobEngineDouble().engine)
        let windows = MainWindows(arguments: [], services: testServices(files), transfers: transfers) { _ in }
        let (first, second) = (windows.window(UUID()), windows.window(UUID()))
        #expect(first.model.prepared != nil && first.model.prepared === second.model.prepared)
        let none = MainWindows(arguments: [], services: testServices(files)) { _ in }.window(UUID())
        #expect(none.model.prepared == nil)
        #expect(none.model.state(of: .startPreparedTransfers) == .disabled(.notAvailableYet))
    }
}

/// What is saved under a name to be sent again.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_TransferLists {
    /// Copies of these files of /left to /right, saved as a list that replaces.
    private func save(_ files: String..., as name: String, _ prepared: PreparedTransfersModel) throws {
        prepared.add(.copy, try files.map { try location("left", $0) }, to: try location("right"))
        prepared.policy = .overwrite
        try prepared.saveList(as: name)
    }

    @Test func aListIsThereAfterARestartAndAddsItsEntriesOnce() async throws {
        try await withJourney { journey in
            try save("a", "b", as: " Site ", journey.prepared)
            journey.prepared.remove(Set(journey.prepared.entries))
            await journey.prepared.saved()
            try await journey.restart()

            let prepared = journey.prepared
            let entries = [try entry(.copy, "a", to: "right"), try entry(.copy, "b", to: "right")]
            let list = SavedTransferList(
                name: "Site", transfers: PreparedTransfers(entries: entries, policy: .overwrite))
            #expect(prepared.savedLists == [list] && prepared.entries.isEmpty && prepared.policy == .ask)

            let other = try entry(.move, "c", to: "third")
            prepared.add(.move, [other.source], to: other.destination)
            for _ in 1...2 {
                prepared.openList(named: "Site")
                #expect(prepared.entries == [other] + entries && prepared.policy == .overwrite)
            }
            prepared.remove([other])
            try await journey.go(nil)
            #expect(journey.specs.map(\.conflictPolicy) == [.overwrite])
            #expect(prepared.entries.isEmpty && prepared.savedLists == [list])
            // And again.
            prepared.openList(named: "Site")
            #expect(prepared.entries == entries && prepared.policy == .overwrite)
        }
    }

    @Test func aMoveIsNotSaved() async throws {
        try await withJourney { journey in
            let prepared = journey.prepared
            #expect(prepared.refusalToSave == .nothingPrepared)
            prepared.add(.copy, [try location("left", "a")], to: try location("right"))
            prepared.add(.move, [try location("left", "b")], to: try location("right"))
            #expect(throws: PreparedTransfersModel.ListRefusal.cannotSave(.moveIsPrepared)) {
                try prepared.saveList(as: "x")
            }
            prepared.setOperation(.copy, of: prepared.groups[1].id)
            #expect(throws: PreparedTransfersModel.ListRefusal.nameIsEmpty) { try prepared.saveList(as: " ") }
            try prepared.saveList(as: "x")
            #expect(prepared.savedLists.count == 1)
        }
    }

    @Test func aNameThatExistsIsAskedAbout() async throws {
        try await withJourney { journey in
            let prepared = journey.prepared
            try save("a", as: "Site", prepared)
            let first = prepared.savedLists
            prepared.add(.copy, [try location("left", "b")], to: try location("right"))
            #expect(throws: PreparedTransfersModel.ListRefusal.nameIsTaken) { try prepared.saveList(as: "site") }
            #expect(prepared.savedLists == first)
            try prepared.saveList(as: "site", replacing: true)
            #expect(prepared.savedLists.map(\.name) == ["site"])
            #expect(prepared.savedLists[0].transfers.entries.count == 2)
        }
    }

    @Test func listsAreRenamedAndDeleted() async throws {
        try await withJourney { journey in
            let prepared = journey.prepared
            try save("a", as: "Two 10", prepared)
            try prepared.saveList(as: "Two 9")
            #expect(prepared.savedLists.map(\.name) == ["Two 9", "Two 10"])
            #expect(throws: PreparedTransfersModel.ListRefusal.nameIsTaken) {
                try prepared.renameList(named: "Two 9", to: "two 10 ")
            }
            #expect(throws: PreparedTransfersModel.ListRefusal.nameIsEmpty) {
                try prepared.renameList(named: "Two 9", to: " ")
            }
            try prepared.renameList(named: "Two 9", to: "TWO 9")
            try prepared.renameList(named: "Two 10", to: "One")
            #expect(prepared.savedLists.map(\.name) == ["One", "TWO 9"])
            await prepared.saved()
            try await journey.restart()
            #expect(journey.prepared.savedLists.map(\.name) == ["One", "TWO 9"])
            journey.prepared.deleteList(named: "One")
            await journey.prepared.saved()
            try await journey.restart()
            #expect(journey.prepared.savedLists.map(\.name) == ["TWO 9"])
        }
    }

    @Test func aListThatCannotBeWrittenShowsThePanel() async throws {
        try await withJourney { journey in
            let window = try await window(journey)
            journey.prepared.add(.copy, [try location("left", "a")], to: try location("right"))
            try window.saveTransferList(as: "Site", replacing: false)
            await journey.prepared.saved()
            await mainActorTurns()
            #expect(window.bottomPanel.tab == nil)

            // A file where the folder should be.
            journey.remove()
            try Data().write(to: journey.folder)
            try window.saveTransferList(as: "Site", replacing: true)
            try window.saveTransferList(as: "Other", replacing: false)
            await journey.prepared.saved()
            await mainActorTurns()
            #expect(window.bottomPanel.tab == .transfers && journey.prepared.problem == .notSaved)
        }
    }

    /// It would be gone at the next launch.
    @Test func nothingIsSavedAsAListWhenTheFileIsNotRead() async throws {
        try await withJourney { journey in
            try FileManager.default.createDirectory(at: journey.folder, withIntermediateDirectories: true)
            try Data(#"{"schemaVersion":9,"content":{}}"#.utf8).write(
                to: journey.folder.appending(path: "transfer-lists.json"))
            try await journey.restart()
            journey.prepared.add(.copy, [try location("left", "a")], to: try location("right"))
            #expect(throws: PreparedTransfersModel.ListRefusal.cannotSave(.listsAreNotRead)) {
                try journey.prepared.saveList(as: "x")
            }
            #expect(try await window(journey).state(of: .manageTransferLists) == .disabled(.listsAreNotRead))
        }
    }

    /// Go would take away an entry that the list adds while the same one is on its way.
    @Test func noListIsOpenedDuringGo() async throws {
        try await withJourney { journey in
            let prepared = journey.prepared
            try save("a", as: "Site", prepared)
            let window = try await window(journey)
            prepared.isOneVolume = { _, _ in
                await MainActor.run {
                    prepared.openList(named: "Site")
                    #expect(window.state(of: .openTransferList("Site")) == .disabled(.nothingPrepared))
                    #expect(window.state(of: .saveTransferList) == .disabled(.nothingPrepared))
                }
                return true
            }
            prepared.remove(Set(prepared.entries))
            prepared.add(.move, [try location("left", "b")], to: try location("right"))
            try await journey.go(nil)
            #expect(prepared.entries.isEmpty)
        }
    }

    @Test func theCommandsOpenTheSheetsAndTheLists() async throws {
        try await withJourney { journey in
            let window = try await window(journey)
            #expect(
                window.commands(inSubmenu: "server.transferLists", or: MenuBar.transferLists) == [
                    .saveTransferList, .manageTransferLists,
                ])
            #expect(window.state(of: .saveTransferList) == .disabled(.nothingPrepared))
            #expect(window.state(of: .manageTransferLists) == .disabled(.noTransferLists))

            try save("a", as: "Site", journey.prepared)
            #expect(
                window.commands(inSubmenu: "server.transferLists", or: MenuBar.transferLists)
                    == [.saveTransferList, .openTransferList("Site"), .manageTransferLists])
            journey.prepared.add(.move, [try location("left", "b")], to: try location("right"))
            #expect(window.state(of: .saveTransferList) == .disabled(.moveIsPrepared))

            journey.prepared.remove(Set(journey.prepared.entries))
            window.perform(.openTransferList("Site"))
            #expect(journey.prepared.entries.count == 1 && window.bottomPanel.tab == .transfers)
            window.perform(.saveTransferList)
            #expect(window.transferListSheet == .save)
            window.transferListSheet = nil
            window.perform(.manageTransferLists)
            #expect(window.transferListSheet == .manage)
        }
    }
}
