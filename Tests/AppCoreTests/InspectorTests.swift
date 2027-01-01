import Credentials
import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import AppCore

private let server = FileSystemID.connection(ConnectionID())

/// A window with /left and /right and an open inspector, on a file system in memory and an engine that the test plays.
@MainActor
private final class Desk {
    let double = JobEngineDouble()
    let transfers: TransferQueueModel
    let connections = ConnectionStates()
    let window: WindowModel
    let inspector: InspectorModel
    let files: InMemoryFileSystem
    private let folders: [PaneFolder]
    private let fileSystem: FileSystemID
    private var revision: UInt64 = 0

    /// What the Finder knows of every item. It is told only when `finderAnswers`.
    var tags: [String] = ["Red"]
    var finderAnswers = true
    private(set) var walks: [Location: AsyncThrowingStream<TreeSize, any Error>.Continuation] = [:]
    private(set) var measured: [Location] = []
    private(set) var cancelled: [Location] = []

    var left: TabModel { window.panes.first.currentTab }
    var specs: [JobSpec] { double.requests.compactMap { if case .submit(let spec) = $0 { spec } else { nil } } }
    var item: InspectorItem? { if case .item(let item) = inspector.content { item } else { nil } }
    var summary: InspectorSummary? { if case .several(let summary) = inspector.content { summary } else { nil } }

    @MainActor private final class Holder { weak var desk: Desk? }

    init(
        in fileSystem: FileSystemID = .local, posixPermissions: Bool = true, readOnly: Bool = false,
        isConnected: Bool = true, isVisible: Bool = true
    ) async throws {
        self.fileSystem = fileSystem
        let filling = InMemoryFileSystem(id: fileSystem)
        for folder in [place("left"), place("right"), place("left", "folder"), place("left", "other")] {
            try await filling.createDirectory(folder)
        }
        try await filling.writeFile(place("left", "a"), Data("12345".utf8))
        try await filling.writeFile(place("left", "b"), Data("123".utf8))
        for name in ["a", "b"] { try await filling.setAttributes(place("left", name), .init(permissions: 0o644)) }
        var capabilities = Capabilities.inMemoryDefault
        capabilities.posixPermissions = posixPermissions
        capabilities.readOnly = readOnly
        files = filling.view(capabilities: capabilities)

        let holder = Holder()
        var engine = double.engine
        engine.measureTree = { location in
            AsyncThrowingStream { continuation in
                MainActor.assumeIsolated {
                    holder.desk?.measured.append(location)
                    holder.desk?.walks[location] = continuation
                }
                continuation.onTermination = { reason in
                    guard case .cancelled = reason else { return }
                    Task { @MainActor in holder.desk?.cancelled.append(location) }
                }
            }
        }
        transfers = TransferQueueModel(engine: engine)
        var services = testServices(files)
        services.finderDetails = { _ in
            guard let desk = await holder.desk else { throw NotMet() }
            return try await desk.finderDetails()
        }
        window = WindowModel(
            first: PaneModel(tab: TabModel(location: try location("left", in: fileSystem))),
            second: PaneModel(tab: TabModel(location: try location("right", in: fileSystem))), transfers: transfers)
        folders = [
            PaneFolder(window: window, side: .first, services: services),
            PaneFolder(window: window, side: .second, services: services),
        ]
        if let connection = fileSystem.connectionID {
            connections.add(connection)
            if isConnected { _ = connections.change(connection, to: .connected) }
        }
        window.inspectorVisible = isVisible
        inspector = InspectorModel(window: window, services: services, connections: connections, pause: .zero)
        window.inspector = inspector
        holder.desk = self
        async let loaded: Void = transfers.load()
        try await double.next(.listJobs).reply(.jobs([]))
        await loaded
        try await until { left.listing.state == .loaded && left.capabilities != nil }
    }

    private func finderDetails() async throws -> FinderDetails {
        try await until { finderAnswers }
        return FinderDetails(tags: tags)
    }

    func at(_ names: String...) throws -> Location {
        Location(fileSystem: fileSystem, path: try VFSPath(components: names.map(name)))
    }

    /// Selects and waits for everything that is read of the selection.
    func show(_ names: String...) async throws {
        left.selection = Selection(names: Set(names.map(name)))
        try await until {
            names.count > 1
                ? summary?.count == names.count : item?.entry?.name == name(names[0]) && inspector.readAt != nil
        }
    }

    /// Accepts the next job, which then runs.
    func accept() async throws -> JobID {
        let call = try await double.nextSubmit()
        guard case .submit(let spec) = call.request else { throw NotMet() }
        let id = UUID()
        call.reply(.jobID(id))
        try await double.next(.listJobs).reply(.jobs([transferJob(id, .running, spec.operation)]))
        try await until { transfers.job(id) != nil }
        return id
    }

    func finish(_ id: JobID, _ state: JobState = .completed, _ error: VFSError? = nil) {
        revision += 1
        let summary = JobSummary(
            warned: 0, frequentErrors: error.map { [JobSummary.ErrorCount(error: $0, count: 1)] } ?? [], warnings: [])
        _ = transfers.receive(
            .jobStateChanged(
                JobStateChange(
                    jobID: id, state: state, pauseReason: nil, counters: transferCounters(), changedDirectories: [],
                    summary: summary, revision: revision)))
    }

    func walk(_ names: String...) async throws -> AsyncThrowingStream<TreeSize, any Error>.Continuation {
        let location = Location(fileSystem: fileSystem, path: try VFSPath(components: names.map(name)))
        try await until { walks[location] != nil }
        return walks.removeValue(forKey: location)!
    }
}

private func place(_ components: String...) -> VFSPath {
    try! VFSPath(components: components.map(name))
}

private func size(_ bytes: UInt64, _ items: Int = 1, unreadable: Int = 0) -> TreeSize {
    TreeSize(bytes: bytes, items: items, unreadableDirectories: unreadable)
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_Inspector {
    // MARK: - What is shown

    @Test func withoutASelectionItShowsTheFolder() async throws {
        let desk = try await Desk()
        try await until { desk.item?.entry != nil }
        #expect(desk.item?.location == (try desk.at("left")))
        #expect(desk.item?.entry?.kind == .directory)
        #expect(desk.inspector.tags == ["Red"])
    }

    @Test func theValuesOfTheListingComeFirst() async throws {
        let desk = try await Desk()
        desk.finderAnswers = false
        desk.left.selection = Selection(names: [name("a")])
        try await until { desk.item?.entry?.name == name("a") }
        #expect(desk.item?.location == (try desk.at("left", "a")))
        #expect(desk.item?.entry?.size == 5 && desk.inspector.mode == 0o644)
        #expect(desk.inspector.tags == nil && desk.inspector.readAt == nil)
        #expect(!desk.inspector.canChange(.tags), "Those that are there would be lost")
        desk.finderAnswers = true
        try await until { desk.inspector.tags == ["Red"] }
        #expect(desk.inspector.readAt != nil && desk.inspector.canChange(.tags))
    }

    @Test func severalItemsHaveASummary() async throws {
        let desk = try await Desk()
        try await desk.show("a", "b")
        #expect(desk.summary?.count == 2 && desk.inspector.size?.bytes == 8)
        #expect(desk.inspector.size?.canCalculate == false)
        #expect(desk.inspector.mode == 0o644 && desk.inspector.isLocked == false && desk.inspector.tags == nil)
        try await desk.files.setAttributes(place("left", "b"), AttributeChanges(permissions: 0o600))
        desk.window.perform(.reload)
        try await until { desk.inspector.mode == nil }
        #expect(!desk.inspector.canChange(.permissions), "They would all get the mode of one")
        #expect(desk.inspector.canChange(.locked))
    }

    @Test func itFollowsTheActivePane() async throws {
        let desk = try await Desk()
        try await desk.show("a")
        desk.window.activePane = .second
        try await until { desk.item?.location.path == place("right") }
    }

    @Test func anItemThatCannotBeReadSaysWhy() async throws {
        let desk = try await Desk()
        try await desk.files.remove(place("left", "a"))
        desk.left.selection = Selection(names: [name("a")])
        try await until { desk.inspector.detailsError == .notFound(place("left", "a")) }
        #expect(desk.item?.entry?.size == 5, "The values of the listing stay")
    }

    @Test func aRefreshReadsTheSameItemAgain() async throws {
        let desk = try await Desk()
        try await desk.show("a")
        desk.tags = ["Blue"]
        desk.window.perform(.reload)
        try await until { desk.inspector.tags == ["Blue"] }
    }

    @Test func aHiddenInspectorReadsNothing() async throws {
        let desk = try await Desk(isVisible: false)
        desk.left.selection = Selection(names: [name("a")])
        try await desk.double.settle()
        #expect(desk.inspector.content == nil && desk.inspector.readAt == nil)
        desk.window.perform(.getInfo)
        try await until { desk.inspector.tags != nil }
        #expect(desk.window.state(of: .showInspector).isChecked)
        desk.window.perform(.getInfo)
        #expect(desk.window.inspectorVisible, "Get Info only opens it")
        desk.window.perform(.showInspector)
        try await until { desk.inspector.content == nil }
    }

    // MARK: - What can be changed

    @Test(arguments: [true, false], [true, false])
    func permissionsNeedTheCapabilityAndAConnection(_ hasPermissions: Bool, _ isConnected: Bool) async throws {
        let desk = try await Desk(in: server, posixPermissions: hasPermissions, isConnected: isConnected)
        desk.left.selection = Selection(names: [name("a")])
        try await until { desk.item?.entry?.name == name("a") }
        #expect(desk.inspector.canChange(.permissions) == (hasPermissions && isConnected))
        #expect(!desk.inspector.canChange(.locked) && !desk.inspector.canChange(.tags), "Only on this Mac")
        #expect(desk.inspector.isLocked == nil)
        desk.inspector.setAccess(.none, for: .everyone)
        try await desk.double.settle()
        #expect(desk.specs.count == (hasPermissions && isConnected ? 1 : 0))
    }

    @Test func nothingCanBeChangedInAReadOnlyPlace() async throws {
        let desk = try await Desk(readOnly: true)
        try await desk.show("a")
        for field in [InspectorField.permissions, .locked, .tags] { #expect(!desk.inspector.canChange(field)) }
    }

    @Test func theLastValuesStayWithoutAConnection() async throws {
        let desk = try await Desk(in: server)
        let connection = try #require(server.connectionID)
        try await desk.show("a")
        let readAt = try #require(desk.inspector.readAt)
        #expect(desk.connections.change(connection, to: .disconnected(.idle)))
        try await until { !desk.inspector.isConnected }
        try await desk.double.settle()
        #expect(desk.item?.entry?.size == 5 && desk.inspector.readAt == readAt)
        #expect(!desk.inspector.canChange(.permissions))
        #expect(desk.window.state(of: .calculateSize) == .disabled(.notConnected))
        #expect(desk.connections.change(connection, to: .connected))
        try await until { desk.inspector.readAt != readAt }
        #expect(desk.inspector.canChange(.permissions))
    }

    // MARK: - Changes

    @Test(arguments: [
        (InspectorAccess.readAndWrite, InspectorAccess.Who.everyone, UInt16(0o4757)), (.none, .owner, 0o4151),
        (.writeOnly, .group, 0o4731), (.readOnly, .group, 0o4751),
    ])
    func accessLeavesTheOtherBits(_ access: InspectorAccess, _ who: InspectorAccess.Who, _ mode: UInt16) {
        #expect(access.applied(to: 0o4751, for: who) == mode)
        #expect(InspectorAccess(mode, for: who) == access)
    }

    @Test func aChangeIsOneJobAndShowsAtOnce() async throws {
        let desk = try await Desk()
        try await desk.show("a")
        desk.inspector.setAccess(.none, for: .everyone)
        #expect(desk.inspector.mode == 0o640 && desk.inspector.isChanging(.permissions))
        desk.inspector.setAccess(.none, for: .group)
        let job = try await desk.accept()
        try await desk.double.settle()
        #expect(
            desk.specs == [
                JobSpec(
                    operation: .setAttributes(
                        targets: [try desk.at("left", "a")], changes: AttributeChanges(permissions: 0o640)))
            ], "One at a time")
        try await desk.files.setAttributes(place("left", "a"), AttributeChanges(permissions: 0o640))
        desk.finish(job)
        try await until { !desk.inspector.isChanging(.permissions) }
        #expect(desk.inspector.mode == 0o640)
        try await until { desk.item?.entry?.permissions?.mode == 0o640 }
        #expect(desk.inspector.failure(.permissions) == nil)
    }

    @Test func severalItemsChangeInOneJob() async throws {
        let desk = try await Desk()
        try await desk.show("a", "b")
        desk.inspector.setLocked(true)
        #expect(desk.inspector.isLocked == true)
        _ = try await desk.accept()
        #expect(
            desk.specs.map(\.operation) == [
                .setAttributes(
                    targets: [try desk.at("left", "a"), try desk.at("left", "b")],
                    changes: AttributeChanges(locked: true))
            ])
    }

    @Test(arguments: [JobState.failed, .completedWithErrors])
    func aFailedJobBringsTheValueBackWithAReason(_ state: JobState) async throws {
        let desk = try await Desk()
        try await desk.show("a")
        desk.inspector.setTags(["Blue", "Red"])
        #expect(desk.inspector.tags == ["Blue", "Red"])
        let job = try await desk.accept()
        desk.finish(job, state, .permissionDenied(place("left", "a")))
        try await until { desk.inspector.failure(.tags) != nil }
        #expect(desk.inspector.failure(.tags)?.error == .permissionDenied(place("left", "a")))
        #expect(desk.inspector.tags == ["Red"] && desk.inspector.canChange(.tags))
        try await desk.double.settle()
        #expect(desk.inspector.failure(.tags) != nil, "Also after the item has been read again")
        desk.inspector.setTags([])
        #expect(desk.inspector.failure(.tags) == nil && desk.inspector.tags == [])
    }

    @Test func aRefusedSubmitBringsTheValueBack() async throws {
        let desk = try await Desk()
        try await desk.show("a")
        desk.inspector.setLocked(true)
        try await desk.double.nextSubmit().fail(.timedOut)
        try await until { desk.inspector.failure(.locked)?.error == .timedOut }
        #expect(desk.inspector.isLocked == false)
    }

    @Test func aCancelledJobBringsTheValueBackWithoutAReason() async throws {
        let desk = try await Desk()
        try await desk.show("a")
        desk.inspector.setLocked(true)
        desk.finish(try await desk.accept(), .cancelled)
        try await until { desk.inspector.isLocked == false }
        #expect(desk.inspector.failure(.locked) == nil)
    }

    @Test func theEndOfAJobDoesNotTouchTheNextItem() async throws {
        let desk = try await Desk()
        try await desk.show("a")
        desk.inspector.setLocked(true)
        let job = try await desk.accept()
        try await desk.show("b")
        #expect(desk.inspector.isLocked == false)
        desk.finish(job, .failed, .timedOut)
        try await desk.double.settle()
        #expect(desk.inspector.failure(.locked) == nil)
    }

    // MARK: - Folder sizes

    @Test func aFolderIsMeasuredOnRequest() async throws {
        let desk = try await Desk()
        try await desk.show("folder")
        #expect(desk.inspector.size?.bytes == nil && desk.inspector.size?.canCalculate == true)
        #expect(desk.measured.isEmpty)
        desk.window.perform(.calculateSize)
        let walk = try await desk.walk("left", "folder")
        #expect(desk.measured == [try desk.at("left", "folder")])
        walk.yield(size(10))
        try await until { desk.inspector.size?.bytes == 10 }
        #expect(desk.inspector.size?.isCalculating == true)
        walk.yield(size(30, 4, unreadable: 1))
        walk.finish()
        try await until { desk.inspector.size?.isCalculating == false }
        #expect(desk.inspector.size?.bytes == 30 && desk.inspector.size?.items == 4)
        #expect(desk.inspector.size?.isAtLeast == true && desk.inspector.size?.canCalculate == false)

        try await desk.show("a")
        #expect(desk.window.state(of: .calculateSize) == .disabled(.noFolderSelected))
        try await desk.show("folder")
        #expect(desk.inspector.size?.bytes == 30, "Kept for the session")
        desk.window.perform(.calculateSize)
        try await desk.double.settle()
        #expect(desk.measured.count == 1)

        desk.window.perform(.reload)
        try await until { desk.inspector.size?.bytes == nil }
        #expect(desk.inspector.size?.canCalculate == true)
    }

    @Test func calculateSizeOpensTheInspector() async throws {
        let desk = try await Desk(isVisible: false)
        desk.left.selection = Selection(names: [name("folder")])
        desk.window.perform(.calculateSize)
        #expect(desk.window.inspectorVisible)
        _ = try await desk.walk("left", "folder")
    }

    /// The entry of the folder itself is not known yet when the command comes.
    @Test func withoutASelectionTheFolderIsMeasured() async throws {
        let desk = try await Desk(isVisible: false)
        desk.window.perform(.calculateSize)
        _ = try await desk.walk("left")
    }

    @Test func severalFoldersAreMeasuredTwoAtATime() async throws {
        let desk = try await Desk()
        try await desk.files.createDirectory(place("left", "third"))
        desk.window.perform(.reload)
        try await until { desk.left.listing.rows.names.contains("third") }
        try await desk.show("a", "folder", "other", "third")
        desk.window.perform(.calculateSize)
        try await until { desk.measured.count == 2 }
        try await desk.double.settle()
        #expect(desk.measured.count == 2)
        for (index, location) in desk.measured.enumerated() {
            desk.walks[location]?.yield(size(UInt64(100 * (index + 1))))
            desk.walks[location]?.finish()
        }
        try await until { desk.measured.count == 3 }
        let last = try #require(desk.walks[desk.measured[2]])
        last.yield(size(1000))
        last.finish()
        try await until { desk.inspector.size?.isCalculating == false }
        #expect(desk.inspector.size?.bytes == 1305 && desk.inspector.size?.items == 3)
    }

    @Test func aWalkThatFailsSaysWhy() async throws {
        let desk = try await Desk()
        try await desk.show("folder")
        desk.window.perform(.calculateSize)
        try await desk.walk("left", "folder").finish(throwing: VFSError.timedOut)
        try await until { desk.inspector.size?.error == .timedOut }
        #expect(desk.inspector.size?.canCalculate == true)
    }

    @Test(arguments: ["escape", "deselect", "navigate", "hide"])
    func aWalkStops(_ how: String) async throws {
        let desk = try await Desk()
        try await desk.show("folder")
        desk.window.perform(.calculateSize)
        try await desk.walk("left", "folder").yield(size(10))
        try await until { desk.inspector.size?.bytes == 10 }
        switch how {
        case "escape":
            #expect(desk.window.state(of: .cancel) == .enabled)
            desk.window.perform(.cancel)
            #expect(desk.left.selection.names == [name("folder")])
        case "deselect": desk.left.selection = Selection(names: [])
        case "navigate": desk.left.navigate(to: try desk.at("right"))
        default: desk.window.perform(.showInspector)
        }
        try await until { desk.cancelled == [try! desk.at("left", "folder")] }
        #expect(!desk.inspector.isCalculating)
        if how == "escape" { #expect(desk.inspector.size?.bytes == nil && desk.inspector.size?.canCalculate == true) }
    }
}
