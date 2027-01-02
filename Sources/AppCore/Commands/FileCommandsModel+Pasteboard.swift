import EngineProtocol
import Foundation
import VFS

/// Drops, the commands of the pasteboard, and copies and moves to the other pane (ui.md sections 4.4 and 4.6).
extension FileCommandsModel {
    // MARK: - While a drag hovers

    /// What is known of the items of a drag, whatever folder it is over. A drag asks with every movement, and can have
    /// 100,000 items.
    struct Hover {
        let sources: [DropSource]
        let items: DropItems
        /// Of the local items, as far as the mount points tell.
        let volumes: Set<VFSPath?>
    }

    /// The badge: from what is known already, no I/O. An item of which only the numbers are known counts as one on the
    /// volume of the folder: a move that turns out to be a copy does less harm than the other way round.
    package func operation(
        for sources: [DropSource], allowed: Set<FileOperation>, choice: OperationChoice, in folder: Location
    ) -> Result<DropOffer, DropRefusal> {
        guard canTakeDrops else { return .failure(.notAvailable) }
        let mountPoints = followVolumes()
        let hover = hover(of: sources, mountPoints)
        let placement = DropPlacement(hover.items, in: folder)
        let volume = folder.path.mountPoint(in: mountPoints)
        let isOneVolume =
            placement.isOneFileSystem
            && (folder.fileSystem != .local || hover.volumes.allSatisfy { $0 == volume })
        return DropFacts(
            placement: placement, isOneVolume: isOneVolume, capabilities: hoverCapabilities[folder] ?? nil,
            isConnected: isConnected(folder.fileSystem)
        ).operation(allowed: allowed, choice: choice)
            .map { DropOffer(operation: $0, isRefusedAtDrop: $0 == .move && !isOneVolume) }
    }

    /// A sheet of the window comes first, as for the commands.
    private var canTakeDrops: Bool { transfers != nil && window?.hasSheet != true }

    /// The mount points now. Another volume can be at the same path since the last hover.
    private func followVolumes() -> Set<VFSPath> {
        let mountPoints = mountPoints()
        if let hoverMountPoints, hoverMountPoints != mountPoints { forgetHover() }
        hoverMountPoints = mountPoints
        return mountPoints
    }

    /// Worked out once for each drag. Whoever asks hands over the same array every time, which is equal without a look at
    /// its items.
    private func hover(of sources: [DropSource], _ mountPoints: Set<VFSPath>) -> Hover {
        if let lastHover, lastHover.sources == sources { return lastHover }
        let items = known(sources.compactMap(\.location))
        let hover = Hover(
            sources: sources,
            items: DropItems(items, hasUnresolved: sources.contains { $0.location == nil }),
            volumes: Set(items.lazy.filter { $0.fileSystem == .local }.map { $0.path.mountPoint(in: mountPoints) }))
        lastHover = hover
        return hover
    }

    /// At the beginning and at the end of a drag: what a folder allows can change between two drags.
    package func forgetHover() {
        lastHover = nil
        hoverMountPoints = nil
        hoverCapabilities = [:]
        hoverRound += 1
    }

    /// Without the locations on servers that this app is not connected to: any app can write one.
    private func known(_ items: [Location]) -> [Location] {
        items.filter { $0.fileSystem == .local || isConnected($0.fileSystem) }
    }

    /// Asks once for each folder what it allows, off the main actor. Call it while a drag hovers. The answer is kept by
    /// folder, because `readOnly` can differ inside one connection (architecture.md section 4.3), and because "/" has
    /// folders of a read-only and of a writable volume.
    package func prepareDrop(in folder: Location) {
        guard hoverCapabilities[folder] == nil, isConnected(folder.fileSystem),
            let fileSystem = fileSystem(folder.fileSystem)
        else { return }
        hoverCapabilities[folder] = .some(nil)
        let round = hoverRound
        Task {
            guard let capabilities = try? await fileSystem.capabilities(at: folder.path), round == hoverRound else {
                return
            }
            hoverCapabilities[folder] = capabilities
        }
    }

    // MARK: - Drop

    /// Decides again with fresh facts and submits at most one job, origin `.dragAndDrop`.
    @discardableResult package func drop(
        _ sources: [DropSource], allowed: Set<FileOperation>, choice: OperationChoice, in folder: Location
    ) -> Task<Void, Never> {
        forgetHover()
        return Task { await put(sources, allowed: allowed, choice: choice, in: folder, origin: .dragAndDrop) }
    }

    /// Returns whether the engine has taken a job. If not, the user has been told, except when everything that was to be
    /// moved is in the folder already.
    @discardableResult private func put(
        _ sources: [DropSource], allowed: Set<FileOperation> = [.move, .copy, .link], choice: OperationChoice,
        in folder: Location, origin: JobSpec.Origin
    ) async -> Bool {
        let isPaste = origin == .user
        var seen: Set<Location> = []
        var items = known(await DropSource.locations(of: sources)).filter { seen.insert($0).inserted }
        if isPaste, choice == .move, items.contains(where: { $0.isDirectly(in: folder) }) {
            items.removeAll { $0.isDirectly(in: folder) }
            if items.isEmpty { return false }
        }

        let capabilities: Capabilities?
        do {
            capabilities = try await self.capabilities(of: folder)
        } catch {
            show(choice.failure(isOneVolume: false), TransferQueueModel.vfsError(error))
            return false
        }
        let placement = DropPlacement(DropItems(items), in: folder)
        var isOneVolume = placement.isOneFileSystem
        if isOneVolume, folder.fileSystem == .local, choice != .copy {
            isOneVolume = await self.isOneVolume(items.map(\.path), folder.path)
        }

        let facts = DropFacts(
            placement: placement, isOneVolume: isOneVolume, capabilities: capabilities,
            isConnected: isConnected(folder.fileSystem))
        let refs = items.map { SourceRef(location: $0) }
        let job: Task<Result<JobID, VFSError>, Never>
        switch facts.operation(allowed: allowed, choice: choice, besideItself: isPaste) {
        case .failure(let refusal):
            show(choice.failure(isOneVolume: isOneVolume), refusal.error(items, folder))
            return false
        case .success(.move):
            // Between volumes the engine copies and deletes, and folders would lose what the copy does not have
            // (local-files.md section 5.2).
            guard isOneVolume else {
                show(.moveNeedsOneVolume)
                return false
            }
            job = submit(.move(sources: refs, destinationDirectory: folder), origin: origin, for: .move)
        case .success(.copy):
            let there = refs.filter { $0.location.isDirectly(in: folder) }
            let others = refs.filter { !$0.location.isDirectly(in: folder) }
            func names(_ refs: [SourceRef]) -> Set<String> {
                Set(refs.map { $0.location.path.name.folding(options: .caseInsensitive, locale: nil) })
            }
            // What is in the folder already gets another name. Nobody is asked for that, but for the others it counts.
            // The jobs run at the same time, so an item that could replace one of those goes with them.
            let parts: [([SourceRef], ConflictPolicy?)] =
                names(there).isDisjoint(with: names(others))
                ? [(others, nil), (there, .keepBoth)] : [(refs, .keepBoth)]
            let copies = parts.filter { !$0.0.isEmpty }
                .map { submit(.copy(sources: $0, destinationDirectory: folder), $1, origin: origin, for: .copy) }
            var isTaken = false
            for copy in copies { if case .success = await copy.value { isTaken = true } }
            return isTaken
        case .success(.link):
            do {
                let links = try items.map { try SymlinkSpec(to: $0, in: folder) }
                job = submit(.createSymlink(links: links), origin: origin, for: .link)
            } catch {
                show(.link, TransferQueueModel.vfsError(error))
                return false
            }
        }
        if case .success = await job.value { return true } else { return false }
    }

    /// Asked now. nil when the file system is not connected.
    private func capabilities(of folder: Location) async throws -> Capabilities? {
        guard isConnected(folder.fileSystem) else { return nil }
        guard let fileSystem = fileSystem(folder.fileSystem) else { throw VFSError.unsupported(operation: "drop") }
        return try await fileSystem.capabilities(at: folder.path)
    }

    // MARK: - Promised files

    /// Nobody has the files yet where they are, so what is said to be a copy moves them on from the staging folder. That
    /// move may go to another volume or to a server, because the user has not forced it.
    private func promisedOperation(
        _ items: DropItems, in folder: Location, _ capabilities: Capabilities?
    ) -> Result<FileOperation, DropRefusal> {
        DropFacts(
            placement: DropPlacement(items, in: folder), isOneVolume: false, capabilities: capabilities,
            isConnected: isConnected(folder.fileSystem)
        ).operation(allowed: [.move], choice: .move)
    }

    /// The badge for files that are nowhere yet, as `operation(for:allowed:choice:in:)`: a copy, whatever the keys say.
    package func operationForPromised(
        allowed: Set<FileOperation>, in folder: Location
    ) -> Result<DropOffer, DropRefusal> {
        guard canTakeDrops, window?.staging != nil else { return .failure(.notAvailable) }
        _ = followVolumes()
        // They will be local items.
        return promisedOperation(DropItems([], hasUnresolved: true), in: folder, hoverCapabilities[folder] ?? nil)
            .flatMap { _ in
                allowed.contains(.copy)
                    ? .success(DropOffer(operation: .copy, isRefusedAtDrop: false)) : .failure(.notAllowedBySource)
            }
    }

    /// Once every receiver has reported: one move job from the staging folder to `folder`, origin `.dragAndDrop`.
    /// `failed` is how many of them have received nothing.
    @discardableResult package func dropPromised(
        _ received: [URL], failed: Int, in staged: DropStaging.Folder, to folder: Location
    ) -> Task<Void, Never> {
        let staging = window?.staging
        return Task {
            guard let staging else { return }
            let items = await staging.received(received, in: staged).map { Location(fileSystem: .local, path: $0) }
            guard !items.isEmpty else {
                show(.promisedFilesMissing(all: true))
                return await staging.notSubmitted(staged)
            }
            do {
                // Receiving can have taken long.
                let capabilities = try await capabilities(of: folder)
                if case .failure(let refusal) = promisedOperation(DropItems(items), in: folder, capabilities) {
                    throw refusal.error(items, folder)
                }
                guard transfers != nil else { throw DropRefusal.notAvailable.error(items, folder) }
                try await staging.willSubmit(staged)
            } catch {
                show(.move, TransferQueueModel.vfsError(error))
                return await staging.notSubmitted(staged)
            }
            // Asks whatever the setting says: a skipped file would stay in the staging folder, where nobody sees it.
            let job = await submit(
                .move(sources: items.map { SourceRef(location: $0) }, destinationDirectory: folder), .ask,
                origin: .dragAndDrop, for: .move,
                onEnd: { _ in
                    // Keeps this model until the job ends, also when the window closes, so that the folder is removed.
                    withExtendedLifetime(self) {}
                    Task { await staging.finished(staged) }
                }
            ).value
            switch job {
            case .success:
                if failed > 0 || items.count < Set(received).count { show(.promisedFilesMissing(all: false)) }
            case .failure(.connectionLost), .failure(.cancelled), .failure(.timedOut):
                // The reply was lost, so the engine may have the job, and then it needs the files. With its mark, the
                // folder is kept for good.
                break
            case .failure: await staging.notSubmitted(staged)
            }
        }
    }

    // MARK: - Commands

    /// On these items of a window.
    func copy(_ items: [Location], from window: WindowModel, isCut: Bool) {
        window.pasteboard.write(items.map { DraggedLocation(location: $0, window: window.id) }, isCut: isCut)
    }

    /// To the other pane, as a paste there would do.
    func put(_ items: [Location], choice: OperationChoice, in folder: Location) {
        // The job belongs to this window and follows its settings, also if it is closed before the folder has answered.
        Task { [window] in
            await put(items.map(DropSource.location), choice: choice, in: folder, origin: .user)
            withExtendedLifetime(window) {}
        }
    }

    /// Moves what has been cut, and everything if `moves`.
    func paste(in folder: Location, from pasteboard: PasteboardModel, moves: Bool) {
        let (sources, cut) = pasteboard.take()
        Task {
            let isTaken = await put(
                sources, choice: moves || cut != nil ? .move : .copy, in: folder, origin: .user)
            if !isTaken, let cut { pasteboard.giveBack(cut) }
        }
    }
}

extension OperationChoice {
    /// What the alert calls it when it is refused.
    fileprivate func failure(isOneVolume: Bool) -> FileCommandFailure {
        switch self {
        case .move: .move
        case .copy: .copy
        case .link: .link
        case .automatic: isOneVolume ? .move : .copy
        }
    }
}

extension DropRefusal {
    fileprivate func error(_ items: [Location], _ folder: Location) -> VFSError {
        switch self {
        case .readOnly: .readOnly
        case .notConnected: .connectionLost
        case .alreadyThere: .alreadyExists(items.first { $0.isDirectly(in: folder) }?.path ?? folder.path)
        // As the engine does.
        case .intoItself: .nameInvalid(folder.path.name)
        case .notAllowedBySource, .notAvailable: .unsupported(operation: "drop")
        }
    }
}

extension SymlinkSpec {
    /// Named like the item. Throws for a path that is not UTF-8, because the target is text and another text would lead
    /// elsewhere.
    fileprivate init(to item: Location, in folder: Location) throws {
        let names = try item.path.components.map { name in
            guard let text = String(validating: name.raw, as: UTF8.self) else {
                throw VFSError.nameInvalid(name.display)
            }
            return text
        }
        guard let name = item.path.components.last else { throw VFSError.nameInvalid("/") }
        self.init(
            at: Location(fileSystem: folder.fileSystem, path: try folder.path.appending(name)),
            target: "/" + names.joined(separator: "/"))
    }
}
