import EngineProtocol
import Foundation
import VFS

/// Drops and the commands of the pasteboard (ui.md sections 4.4 and 4.6).
extension FileCommandsModel {
    // MARK: - While a drag hovers

    /// What the last hover was over. A drag asks with every movement, and can have 100,000 items.
    struct Hover {
        let sources: [DropSource]
        let folder: Location
        let mountPoints: Set<VFSPath>
        let placement: DropPlacement
        let isOneVolume: Bool
    }

    /// The badge: from what is known already, no I/O. An item of which only the numbers are known counts as one on the
    /// volume of the folder: a move that turns out to be a copy does less harm than the other way round.
    package func operation(
        for sources: [DropSource], allowed: Set<FileOperation>, choice: OperationChoice, in folder: Location
    ) -> Result<FileOperation, DropRefusal> {
        // A sheet of the window comes first, as for the commands.
        guard transfers != nil, window?.hasSheet != true else { return .failure(.notAvailable) }
        let hover = hover(of: sources, in: folder)
        return DropFacts(
            placement: hover.placement, isOneVolume: hover.isOneVolume, capabilities: hoverCapabilities[folder] ?? nil,
            isConnected: isConnected(folder.fileSystem)
        ).operation(allowed: allowed, choice: choice)
    }

    private func hover(of sources: [DropSource], in folder: Location) -> Hover {
        let mountPoints = mountPoints()
        if let lastHover, lastHover.mountPoints != mountPoints {
            // Another volume can be at the same path now.
            forgetHover()
        } else if let lastHover, lastHover.folder == folder, lastHover.sources == sources {
            return lastHover
        }
        let items = known(sources.compactMap(\.location))
        let placement = DropPlacement(items, hasUnresolved: sources.contains { $0.location == nil }, in: folder)
        let volume = volume(of: folder.path, in: mountPoints)
        let hover = Hover(
            sources: sources, folder: folder, mountPoints: mountPoints, placement: placement,
            isOneVolume: placement.isOneFileSystem
                && (folder.fileSystem != .local
                    || items.allSatisfy { self.volume(of: $0.path, in: mountPoints) == volume })
        )
        lastHover = hover
        return hover
    }

    /// Whether the last hover was between two volumes, as far as the mount points tell. A forced move is refused when it is
    /// dropped, because only the drop knows for certain.
    package var hoverIsBetweenVolumes: Bool { lastHover?.isOneVolume == false }

    /// At the beginning and at the end of a drag: what a folder allows can change between two drags.
    package func forgetHover() {
        lastHover = nil
        hoverCapabilities = [:]
        hoverRound += 1
    }

    /// The longest mount point that the path is in.
    private func volume(of path: VFSPath, in mountPoints: Set<VFSPath>) -> VFSPath? {
        mountPoints.filter { path.components.starts(with: $0.components) }
            .max { $0.components.count < $1.components.count }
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
        let placement = DropPlacement(items, in: folder)
        var isOneVolume = placement.isOneFileSystem
        if isOneVolume, folder.fileSystem == .local, choice != .copy {
            isOneVolume = await self.isOneVolume(items.map(\.path), folder.path)
        }

        let facts = DropFacts(
            placement: placement, isOneVolume: isOneVolume, capabilities: capabilities,
            isConnected: isConnected(folder.fileSystem))
        let refs = items.map { SourceRef(location: $0) }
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
            return await submit(.move(sources: refs, destinationDirectory: folder), origin: origin, for: .move).value
                != nil
        case .success(.copy):
            return await submit(
                .copy(sources: refs, destinationDirectory: folder), placement.isAlreadyThere ? .keepBoth : .ask,
                origin: origin, for: .copy
            ).value != nil
        case .success(.link):
            do {
                let links = try items.map { try SymlinkSpec(to: $0, in: folder) }
                return await submit(.createSymlink(links: links), origin: origin, for: .link).value != nil
            } catch {
                show(.link, TransferQueueModel.vfsError(error))
                return false
            }
        }
    }

    /// Asked now. nil when the file system is not connected.
    private func capabilities(of folder: Location) async throws -> Capabilities? {
        guard isConnected(folder.fileSystem) else { return nil }
        guard let fileSystem = fileSystem(folder.fileSystem) else { throw VFSError.unsupported(operation: "drop") }
        return try await fileSystem.capabilities(at: folder.path)
    }

    // MARK: - Promised files

    /// Once every receiver has reported: one move job from the staging folder to `folder`, origin `.dragAndDrop`.
    /// `failed` is how many of them have received nothing.
    ///
    /// The move may go to another volume or to a server, because the user has not forced a move: nobody has the files yet
    /// where they are.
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
                let facts = DropFacts(
                    placement: DropPlacement(items, in: folder), isOneVolume: false,
                    capabilities: try await capabilities(of: folder), isConnected: isConnected(folder.fileSystem))
                let operation = facts.operation(allowed: [.move], choice: .move)
                if case .failure(let refusal) = operation { throw refusal.error(items, folder) }
                guard transfers != nil else { throw DropRefusal.notAvailable.error(items, folder) }
                try await staging.willSubmit(staged)
            } catch {
                show(.move, TransferQueueModel.vfsError(error))
                return await staging.notSubmitted(staged)
            }
            // The reply was lost, so the engine may have the job, and then it needs the files.
            var mayBeTaken = false
            let job = await submit(
                .move(sources: items.map { SourceRef(location: $0) }, destinationDirectory: folder),
                origin: .dragAndDrop, for: .move,
                onEnd: { _ in
                    // Keeps this model until the job ends, also when the window closes, so that the folder is removed.
                    withExtendedLifetime(self) {}
                    Task { await staging.finished(staged) }
                },
                onError: { mayBeTaken = [.connectionLost, .cancelled, .timedOut].contains($0) }
            ).value
            if job == nil {
                // With its mark, the folder is kept for good.
                if !mayBeTaken { await staging.notSubmitted(staged) }
            } else if failed > 0 || items.count < Set(received).count {
                show(.promisedFilesMissing(all: false))
            }
        }
    }

    // MARK: - Commands

    /// On these items of a window.
    func copy(_ items: [Location], from window: WindowModel, isCut: Bool) {
        window.pasteboard.write(items.map { DraggedLocation(location: $0, window: window.id) }, isCut: isCut)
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
