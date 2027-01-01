import ConnectionStore
import Foundation

/// The lists that the user has saved (transfers.md section 5.1).
extension PreparedTransfersModel {
    public enum ListRefusal: Error, Equatable, Sendable {
        /// Or Go is under way.
        case nothingPrepared
        /// The source of a move would be gone the next time.
        case moveIsPrepared
        /// The file could not be read, or not yet, and so the list would not be kept.
        case listsAreNotRead
        case nameIsEmpty
        /// Another list has it.
        case nameIsTaken
    }

    /// Why what is prepared cannot be saved as a list now.
    public var refusalToSave: ListRefusal? {
        if entries.isEmpty || isStarting { return .nothingPrepared }
        if entries.contains(where: { $0.operation == .move }) { return .moveIsPrepared }
        return canKeepLists ? nil : .listsAreNotRead
    }

    /// The list of this name. Case and the form of the letters do not matter, and neither do spaces around it.
    public func savedList(named name: String) -> SavedTransferList? {
        let name = Self.trimmed(name)
        return savedLists.first { Self.isSame($0.name, name) }
    }

    /// `replacing`: the user has agreed to replace the list that has the name.
    public func saveList(as name: String, replacing: Bool = false) throws(ListRefusal) {
        if let refusalToSave { throw refusalToSave }
        let name = Self.trimmed(name)
        if name.isEmpty { throw .nameIsEmpty }
        if !replacing, savedList(named: name) != nil { throw .nameIsTaken }
        let others = savedLists.filter { !Self.isSame($0.name, name) }
        let list = SavedTransferList(name: name, transfers: PreparedTransfers(entries: entries, policy: policy))
        savedLists = Self.sorted(others + [list])
        changed()
    }

    /// Adds its entries to what is prepared, for which its policy counts from now on. Not during Go, which would remove
    /// an entry that it has just started.
    public func openList(named name: String) {
        guard !isStarting, let transfers = savedList(named: name)?.transfers else { return }
        add(transfers.entries)
        policy = transfers.policy
    }

    public func renameList(named old: String, to new: String) throws(ListRefusal) {
        let new = Self.trimmed(new)
        if new.isEmpty { throw .nameIsEmpty }
        guard let index = savedLists.firstIndex(where: { Self.isSame($0.name, old) }) else { return }
        if !Self.isSame(old, new), savedList(named: new) != nil { throw .nameIsTaken }
        savedLists[index].name = new
        savedLists = Self.sorted(savedLists)
        changed()
    }

    public func deleteList(named name: String) {
        savedLists.removeAll { Self.isSame($0.name, name) }
        changed()
    }

    static func sorted(_ lists: [SavedTransferList]) -> [SavedTransferList] {
        lists.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func trimmed(_ name: String) -> String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private static func isSame(_ one: String, _ other: String) -> Bool {
        one.compare(other, options: .caseInsensitive) == .orderedSame
    }
}
