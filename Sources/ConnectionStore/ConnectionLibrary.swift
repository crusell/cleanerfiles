import Foundation
import VFS

/// The one owner of the saved data: connections.json, favourites.json, sync-presets.json
/// and trust.json. Every method is synchronous
/// inside the actor, so no other change can come between a change and its write.
public actor ConnectionLibrary {
    /// ~/Library/Application Support/org.crusell.cleanerfiles/Store. Computing it creates nothing.
    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("org.crusell.cleanerfiles/Store", isDirectory: true)
    }

    public private(set) var contents: LibraryContents
    /// Why presets cannot be kept: their file is damaged or from a newer version, and stays as it is. nil when all is well.
    public private(set) var syncPresetsProblem: StoreFileError?
    private var trust: [ConnectionTrust]
    private var continuations: [UUID: AsyncStream<LibraryContents>.Continuation] = [:]
    private let home: String
    private let connectionsFile: StoreFile<ConnectionsFile>
    private let favouritesFile: StoreFile<[FavouriteFolder]>
    private let trustFile: StoreFile<[ConnectionTrust]>
    private let syncPresetsFile: StoreFile<[SyncPreset]>

    /// Loads connections.json, favourites.json, sync-presets.json and trust.json. Missing files mean empty, or the default favourites;
    /// nothing is created. Throws, and overwrites nothing, only if a file cannot be read, is damaged or is newer. Records are NOT validated here.
    /// A damaged or newer sync-presets.json does not throw: see `syncPresetsProblem`.
    public init(directory: URL, defaultFavourites: [FavouriteFolder] = []) throws {
        try self.init(
            directory: directory, defaultFavourites: defaultFavourites, home: NSHomeDirectory(), beforeRename: {})
    }

    package init(
        directory: URL, defaultFavourites: [FavouriteFolder] = [], home: String,
        beforeRename: @escaping @Sendable () throws -> Void
    ) throws {
        self.home = home
        connectionsFile = StoreFile(
            url: directory.appendingPathComponent("connections.json"), beforeRename: beforeRename)
        favouritesFile = StoreFile(
            url: directory.appendingPathComponent("favourites.json"), beforeRename: beforeRename)
        trustFile = StoreFile(url: directory.appendingPathComponent("trust.json"), beforeRename: beforeRename)
        syncPresetsFile = StoreFile(
            url: directory.appendingPathComponent("sync-presets.json"), beforeRename: beforeRename)

        let stored = try connectionsFile.load()
        var loaded = LibraryContents(
            connections: stored?.connections ?? [], groups: stored?.groups ?? [],
            favourites: try favouritesFile.load() ?? defaultFavourites)
        do {
            loaded.syncPresets = try syncPresetsFile.load() ?? []
        } catch let problem as StoreFileError {
            syncPresetsProblem = problem
        }
        loaded.normalise()
        contents = loaded
        let known = Set(loaded.connections.map(\.id))
        trust = (try trustFile.load() ?? []).filter { known.contains($0.connectionID) }
    }

    // MARK: - Changes

    /// The current contents at once, then the contents after each change. Independent stream per call, newest only.
    public func changes() -> AsyncStream<LibraryContents> {
        changes(bufferingPolicy: .bufferingNewest(1))
    }

    package func changes(
        bufferingPolicy: AsyncStream<LibraryContents>.Continuation.BufferingPolicy
    ) -> AsyncStream<LibraryContents> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: LibraryContents.self, bufferingPolicy: bufferingPolicy)
        let key = UUID()
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeContinuation(key) }
        }
        continuations[key] = continuation
        continuation.yield(contents)
        return stream
    }

    private func removeContinuation(_ key: UUID) {
        continuations[key] = nil
    }

    /// Applies `body` to a copy, validates what it added or edited, writes and publishes. A stored record that is
    /// invalid can still be moved, ungrouped or deleted and never blocks another change. The contents are always
    /// normalised, so `body` can use a count as the next index.
    package func update(_ body: (inout LibraryContents) throws -> Void) throws {
        var new = contents
        try body(&new)
        new.normalise()
        guard new != contents else { return }
        let accepted = Set(contents.connections.map(\.unplaced))
        for connection in new.connections where !accepted.contains(connection.unplaced) {
            try connection.validate()
        }

        // Trust given to one server is not valid for another. It goes first, so that a failure in between can only
        // make the app ask again.
        let stillTrusted = trust.filter { entry in
            guard let old = contents.connections.first(where: { $0.id == entry.connectionID }),
                let edited = new.connections.first(where: { $0.id == entry.connectionID })
            else { return true }
            return old.hasAddress(of: edited)
        }
        if stillTrusted != trust {
            try trustFile.save(stillTrusted)
            trust = stillTrusted
        }

        // The next write is the commit point. What follows it only cleans up, and loading repeats the clean-up.
        if new.connections != contents.connections || new.groups != contents.groups {
            try connectionsFile.save(ConnectionsFile(connections: new.connections, groups: new.groups))
            if new.favourites != contents.favourites {
                try? favouritesFile.save(new.favourites)
            }
            let known = Set(new.connections.map(\.id))
            let kept = trust.filter { known.contains($0.connectionID) }
            if kept != trust {
                trust = kept
                try? trustFile.save(kept)
            }
        } else if new.favourites != contents.favourites {
            try favouritesFile.save(new.favourites)
        }
        // Only `save` and `deleteSyncPreset` change them, and nothing else with them.
        if new.syncPresets != contents.syncPresets {
            try syncPresetsFile.save(new.syncPresets)
        }

        contents = new
        for continuation in continuations.values {
            continuation.yield(new)
        }
    }

    // MARK: - Connections

    /// Creates or edits. A new record, or one that changes group, goes last in its group.
    public func save(_ connection: ConnectionSpec) throws {
        var spec = connection.abbreviatingHome(home)
        // Also when nothing changed, so that an invalid stored record is not accepted again.
        try spec.validate()
        try update { contents in
            let position = contents.connections.firstIndex { $0.id == spec.id }
            if let position, contents.connections[position].groupID == spec.groupID {
                spec.sortIndex = contents.connections[position].sortIndex
            } else {
                spec.sortIndex = contents.connections.count { $0.groupID == spec.groupID }
            }
            if let position {
                contents.connections[position] = spec
            } else {
                contents.connections.append(spec)
            }
        }
    }

    /// Edits a stored record in one step with the write. nil, and no change, when it is gone. A new group puts it last
    /// there.
    package func edit(_ id: ConnectionID, _ body: (inout ConnectionSpec) -> Void) throws -> ConnectionSpec? {
        try update { contents in
            guard let position = contents.connections.firstIndex(where: { $0.id == id }) else { return }
            var spec = contents.connections[position]
            body(&spec)
            spec = spec.abbreviatingHome(home)
            // Also when nothing changed, as in `save`.
            try spec.validate()
            if spec.groupID != contents.connections[position].groupID {
                spec.sortIndex = contents.connections.count { $0.groupID == spec.groupID }
            }
            contents.connections[position] = spec
        }
        return contents.connections.first { $0.id == id }
    }

    public func deleteConnection(_ id: ConnectionID) throws {
        try update { $0.connections.removeAll { $0.id == id } }
    }

    public func moveConnection(_ id: ConnectionID, toGroup groupID: UUID?, at index: Int) throws {
        try update { contents in
            guard let position = contents.connections.firstIndex(where: { $0.id == id }) else {
                throw VFSError.unsupported(operation: "moveConnection")
            }
            contents.connections[position].groupID = groupID
            contents.connections.move(position, to: index, by: \.sortIndex) { $0.groupID == groupID }
        }
    }

    /// Puts these in this order before `next`, or at the end when it is not in the group. What is gone is left out.
    public func moveConnections(_ ids: [ConnectionID], toGroup groupID: UUID?, before next: ConnectionID?) throws {
        try update { contents in
            for id in ids {
                guard let position = contents.connections.firstIndex(where: { $0.id == id }) else { continue }
                contents.connections[position].groupID = groupID
                let others = contents.connections(in: groupID).filter { $0.id != id }
                contents.connections.move(
                    position, to: others.firstIndex { $0.id == next } ?? others.count, by: \.sortIndex
                ) { $0.groupID == groupID }
            }
        }
    }

    /// The copy is placed directly after the original. It does not sync, and nothing trusted for the original is
    /// trusted for it.
    @discardableResult
    public func duplicate(_ id: ConnectionID) throws -> ConnectionSpec {
        guard let original = contents.connections.first(where: { $0.id == id }) else {
            throw VFSError.unsupported(operation: "duplicate")
        }
        var copy = original.withID(ConnectionID())
        copy.name += " copy"
        copy.syncWithICloud = false
        copy.sortIndex = original.sortIndex + 1
        try update { contents in
            contents.connections.append(copy)
            contents.connections.move(
                contents.connections.count - 1, to: copy.sortIndex, by: \.sortIndex
            ) { $0.groupID == copy.groupID }
        }
        return copy
    }

    // MARK: - Groups and favourite folders

    public func save(_ group: ConnectionGroup) throws {
        guard group.name.isDisplayName else { throw VFSError.nameInvalid(ConnectionField.name.rawValue) }
        try update { $0.groups.upsert(group, by: \.sortIndex) }
    }

    /// Its connections become ungrouped.
    public func deleteGroup(_ id: UUID) throws {
        try update { $0.groups.removeAll { $0.id == id } }
    }

    public func moveGroup(_ id: UUID, to index: Int) throws {
        try update { try $0.groups.move(id, to: index, by: \.sortIndex, operation: "moveGroup") }
    }

    public func save(_ favourite: FavouriteFolder) throws {
        try update { contents in
            contents.favourites.upsert(favourite, by: \.sortIndex)
            // Normalising drops a favourite on a connection that is not saved.
            contents.normalise()
            guard contents.favourites.contains(where: { $0.id == favourite.id }) else {
                throw VFSError.unsupported(operation: "saveFavourite")
            }
        }
    }

    public func deleteFavourite(_ id: UUID) throws {
        try update { $0.favourites.removeAll { $0.id == id } }
    }

    public func moveFavourite(_ id: UUID, to index: Int) throws {
        try update { try $0.favourites.move(id, to: index, by: \.sortIndex, operation: "moveFavourite") }
    }

    // MARK: - Trust, kept on this Mac only: never exported, synced or duplicated

    /// SHA-256 of the leaf certificate in DER form.
    public func certificatePin(for id: ConnectionID) -> Data? {
        trust.first { $0.connectionID == id }?.certificateSHA256
    }

    /// nil deletes a stale pin.
    public func setCertificatePin(_ sha256: Data?, for id: ConnectionID) throws {
        try updateTrust(of: id, operation: "setCertificatePin") { $0.certificateSHA256 = sha256 }
    }

    /// Does nothing unless the connection is saved and still has the protocol, host and port of `spec`, for which the
    /// certificate was accepted.
    public func storeCertificatePin(_ sha256: Data, acceptedFor spec: ConnectionSpec) throws {
        guard sha256.count == 32 else { throw VFSError.unsupported(operation: "storeCertificatePin") }
        guard contents.connections.contains(where: { $0.id == spec.id && $0.hasAddress(of: spec) }) else { return }
        try setCertificatePin(sha256, for: spec.id)
    }

    /// Only if this pin is still the stored one.
    public func deleteCertificatePin(_ sha256: Data, for id: ConnectionID) throws {
        guard certificatePin(for: id) == sha256 else { return }
        try setCertificatePin(nil, for: id)
    }

    /// Only if the saved connection still has the protocol, host and port of `spec`.
    public func hasAcknowledgedUnencrypted(_ spec: ConnectionSpec) -> Bool {
        contents.connections.contains { $0.id == spec.id && $0.hasAddress(of: spec) }
            && trust.contains { $0.connectionID == spec.id && $0.acknowledgedUnencrypted }
    }

    /// Does nothing if the saved connection has another protocol, host or port than `spec`, for which the user accepted
    /// it.
    public func acknowledgeUnencrypted(acceptedFor spec: ConnectionSpec) throws {
        if let saved = contents.connections.first(where: { $0.id == spec.id }), !saved.hasAddress(of: spec) { return }
        try updateTrust(of: spec.id, operation: "acknowledgeUnencrypted") { $0.acknowledgedUnencrypted = true }
    }

    private func updateTrust(of id: ConnectionID, operation: String, _ body: (inout ConnectionTrust) -> Void) throws {
        guard contents.connections.contains(where: { $0.id == id }) else {
            throw VFSError.unsupported(operation: operation)
        }
        var new = trust
        let position = new.firstIndex { $0.connectionID == id }
        var entry = position.map { new[$0] } ?? ConnectionTrust(connectionID: id)
        body(&entry)
        if let position {
            new[position] = entry
        } else {
            new.append(entry)
        }
        new.removeAll { $0 == ConnectionTrust(connectionID: $0.connectionID) }
        guard new != trust else { return }
        try trustFile.save(new)
        trust = new
    }
}

extension ConnectionSpec {
    /// The same protocol, host and port, and for S3 and WebDAV the same URL: what is trusted for one is trusted for the
    /// other.
    package func hasAddress(of other: ConnectionSpec) -> Bool {
        `protocol` == other.protocol && host == other.host && port == other.port
            && normalAddress == other.normalAddress
    }

    /// `addressURL` with scheme and host in lower case, the port of `endpoint` and no last slash; the text as it is if
    /// it is no URL.
    private var normalAddress: String? {
        guard let url = addressURL, let scheme = url.scheme?.lowercased() else { return addressText }
        let (host, port) = endpoint
        var path = url.path(percentEncoded: true)
        while path.hasSuffix("/") { path.removeLast() }
        return "\(scheme)://\(host.lowercased()):\(port.map(String.init) ?? "")\(path)"
    }

    /// Without its place in the library, which validation does not concern.
    fileprivate var unplaced: ConnectionSpec {
        var copy = self
        copy.groupID = nil
        copy.sortIndex = 0
        return copy
    }
}

extension Array {
    /// Puts the element at `position` at `index` (clamped) among the matching ones and numbers those 0...n-1.
    fileprivate mutating func move(
        _ position: Int, to index: Int, by key: WritableKeyPath<Element, Int>,
        where matches: (Element) -> Bool = { _ in true }
    ) {
        var order = positions(by: key, where: matches).filter { $0 != position }
        order.insert(position, at: Swift.min(Swift.max(index, 0), order.count))
        for (number, element) in order.enumerated() {
            self[element][keyPath: key] = number
        }
    }
}

extension Array where Element: Identifiable {
    /// Replaces the element with the same identity in its place in the order, or adds this one last.
    mutating func upsert(_ element: Element, by key: WritableKeyPath<Element, Int>) {
        var element = element
        if let position = firstIndex(where: { $0.id == element.id }) {
            element[keyPath: key] = self[position][keyPath: key]
            self[position] = element
        } else {
            element[keyPath: key] = count
            append(element)
        }
    }

    fileprivate mutating func move(
        _ id: Element.ID, to index: Int, by key: WritableKeyPath<Element, Int>, operation: String
    ) throws {
        guard let position = firstIndex(where: { $0.id == id }) else {
            throw VFSError.unsupported(operation: operation)
        }
        move(position, to: index, by: key)
    }
}
