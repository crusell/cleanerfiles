import ConnectionStore
import Credentials
import Diagnostics
import Foundation
import Observation
import VFS

/// The saved connections and their groups, for the Connections window (ui.md section 7).
@MainActor @Observable
public final class ConnectionListModel {
    public enum Status: Equatable, Sendable { case loading, ready, unreadable }

    public struct Section: Identifiable, Equatable, Sendable {
        /// nil for the connections without a group.
        public let group: ConnectionGroup?
        public let connections: [ConnectionSpec]
        public var id: UUID? { group?.id }
    }

    public private(set) var status = Status.loading
    public private(set) var contents = LibraryContents()
    public var filter = ""
    public var selection: Set<ConnectionID> = []
    /// The last change could not be stored.
    public private(set) var couldNotStore = false

    /// The one library of the app, which `SidebarModel` opens. nil when the saved data cannot be read.
    @ObservationIgnored package let library: Task<ConnectionLibrary?, Never>
    @ObservationIgnored private let coordinator: PromptCoordinator
    @ObservationIgnored private let log = Log(.appCore)
    @ObservationIgnored private var following: Task<Void, Never>?

    package init(library: Task<ConnectionLibrary?, Never>, coordinator: PromptCoordinator) {
        self.library = library
        self.coordinator = coordinator
        following = Task { [weak self, library] in
            guard let changes = await library.value?.changes() else {
                self?.status = .unreadable
                return
            }
            for await contents in changes { self?.show(contents) }
        }
    }

    deinit { following?.cancel() }

    private func show(_ contents: LibraryContents) {
        self.contents = contents
        status = .ready
    }

    /// The connections without a group first, then the groups, which is the order of an export. An empty group shows
    /// only while nothing is filtered.
    public var sections: [Section] {
        let groups: [ConnectionGroup?] = [nil] + contents.sortedGroups
        return groups.compactMap { group in
            let connections = contents.connections(in: group?.id).filter { $0.matches(filter: filter) }
            guard !connections.isEmpty || (group != nil && filter.isEmpty) else { return nil }
            return Section(group: group, connections: connections)
        }
    }

    public func connection(_ id: ConnectionID) -> ConnectionSpec? {
        contents.connections.first { $0.id == id }
    }

    public func dismissProblem() {
        couldNotStore = false
    }

    // MARK: - Changes

    public func toggleFavourite(_ id: ConnectionID) async {
        await change { try await $0.toggleFavourite(id) }
    }

    /// Puts these in this order before `next`, or at the end of the group.
    public func move(_ ids: [ConnectionID], toGroup group: UUID?, before next: ConnectionID?) async {
        await change { try await $0.moveConnections(ids, toGroup: group, before: next) }
    }

    /// `index`: the place among the groups without this one.
    public func moveGroup(_ id: UUID, to index: Int) async {
        await change { try await $0.moveGroup(id, to: index) }
    }

    /// nil when it could not be stored.
    public func addGroup(named name: String) async -> UUID? {
        let group = ConnectionGroup(name: name)
        return await change { library in
            try await library.save(group)
            return group.id
        }
    }

    public func renameGroup(_ id: UUID, to name: String) async {
        await change { try await $0.renameGroup(id, to: name) }
    }

    /// Its connections become ungrouped.
    public func deleteGroup(_ id: UUID) async {
        await change { try await $0.deleteGroup(id) }
    }

    /// The copy is selected. It has no secret.
    public func duplicate(_ id: ConnectionID) async -> ConnectionID? {
        let copy = await change { try await $0.duplicate(id).id }
        if let copy { selection = [copy] }
        return copy
    }

    /// Deletes the records, and then the passwords kept for them. Host keys stay, and nothing is disconnected.
    public func delete(_ ids: Set<ConnectionID>) async {
        guard let deleted = await change({ try await $0.deleteConnections(ids) }) else { return }
        selection.subtract(deleted)
        for id in deleted {
            // The store logs a failure, and the launch sweep finds what stayed.
            try? await coordinator.credentials.forgetPassword(forConnection: id)
        }
    }

    // MARK: - Export and import

    /// nil means all.
    public func exportData(of ids: Set<ConnectionID>?) async throws -> Data {
        guard let library = await library.value else { throw CocoaError(.fileReadUnknown) }
        return try await library.exportData(for: ids)
    }

    /// Adds the chosen connections and selects them. False when they could not be stored.
    public func add(_ choice: ConnectionImportChoice) async -> Bool {
        let imported = choice.chosenImport
        guard await change({ try await $0.add(imported) }) != nil else { return false }
        if !imported.connections.isEmpty { selection = Set(imported.connections.map(\.id)) }
        return true
    }

    /// Makes the change and shows what is then stored. nil when it failed.
    @discardableResult
    private func change<Value: Sendable>(
        _ body: @Sendable (ConnectionLibrary) async throws -> Value
    ) async -> Value? {
        guard let library = await library.value else {
            couldNotStore = true
            return nil
        }
        var value: Value?
        do {
            value = try await body(library)
        } catch {
            log.error("Cannot store the connections: \(.public(String(reflecting: type(of: error))))")
        }
        couldNotStore = value == nil
        show(await library.contents)
        return value
    }
}

extension ConnectionSpec {
    /// Whether the name, the host or the user holds `filter`. An empty one matches all.
    func matches(filter: String) -> Bool {
        filter.isEmpty || [name, host, user ?? ""].contains { $0.localizedStandardContains(filter) }
    }
}

extension ConnectionLibrary {
    /// On the stored record, so that it cannot undo an edit made meanwhile.
    fileprivate func toggleFavourite(_ id: ConnectionID) throws {
        try update { contents in
            guard let position = contents.connections.firstIndex(where: { $0.id == id }) else { return }
            contents.connections[position].isFavourite.toggle()
        }
    }

    /// A group that has been deleted does not come back.
    fileprivate func renameGroup(_ id: UUID, to name: String) throws {
        guard var group = contents.groups.first(where: { $0.id == id }) else { return }
        group.name = name
        try save(group)
    }

    /// What was there to delete.
    fileprivate func deleteConnections(_ ids: Set<ConnectionID>) throws -> [ConnectionID] {
        let deleted = contents.connections.map(\.id).filter(ids.contains)
        try update { $0.connections.removeAll { ids.contains($0.id) } }
        return deleted
    }
}
