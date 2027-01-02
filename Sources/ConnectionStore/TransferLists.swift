import Foundation
import VFS

/// The content of transfer-lists.json (transfers.md section 5.1): locations and names only, never credentials.
public struct TransferListContent: Codable, Equatable, Sendable {
    public var prepared: PreparedTransfers
    public var lists: [SavedTransferList]

    public init() { self.init(prepared: PreparedTransfers(), lists: []) }

    public init(prepared: PreparedTransfers, lists: [SavedTransferList]) {
        self.prepared = prepared
        self.lists = lists
    }

    /// A file from before there were lists has none.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        prepared = try container.decode(PreparedTransfers.self, forKey: .prepared)
        lists = try container.decodeIfPresent([SavedTransferList].self, forKey: .lists) ?? []
    }
}

/// What the user keeps to send again.
public struct SavedTransferList: Codable, Equatable, Sendable {
    public var name: String
    public var transfers: PreparedTransfers

    public init(name: String, transfers: PreparedTransfers) {
        self.name = name
        self.transfers = transfers
    }
}

/// What was collected and not started.
public struct PreparedTransfers: Codable, Equatable, Sendable {
    /// What happens to a file that exists. `EngineProtocol` has the same names for them.
    public enum Policy: String, Codable, CaseIterable, Sendable {
        case ask, skip, overwrite, overwriteIfNewer, keepBoth
    }

    public var entries: [PreparedTransfer]
    public var policy: Policy

    public init(entries: [PreparedTransfer] = [], policy: Policy = .ask) {
        self.entries = entries
        self.policy = policy
    }
}

/// One item that is to go to one folder.
public struct PreparedTransfer: Codable, Hashable, Sendable {
    public enum Operation: String, Codable, CaseIterable, Sendable { case copy, move }

    public var operation: Operation
    public var source: Location
    public var destination: Location

    public init(operation: Operation, source: Location, destination: Location) {
        self.operation = operation
        self.source = source
        self.destination = destination
    }
}

/// The one owner of transfer-lists.json.
public actor TransferListStore {
    public struct Loaded: Equatable, Sendable {
        public var lists: TransferListContent
        /// The name in the same folder that a damaged file has now.
        public var damagedFile: String?

        package init(lists: TransferListContent, damagedFile: String? = nil) {
            self.lists = lists
            self.damagedFile = damagedFile
        }
    }

    private struct NotLoaded: Error {}

    private let directory: URL
    private let url: URL
    private let file: StoreFile<TransferListContent>
    private var hasLoaded = false

    /// Reads and creates nothing.
    public init(directory: URL) { self.init(directory: directory, beforeRename: {}) }

    package init(directory: URL, beforeRename: @escaping @Sendable () throws -> Void) {
        self.directory = directory
        url = directory.appendingPathComponent("transfer-lists.json")
        file = StoreFile(url: url, beforeRename: beforeRename)
    }

    /// A damaged file gets another name. Throws, and leaves the file as it is, if that cannot be read or is newer.
    public func load() throws -> Loaded {
        let loaded: Loaded
        do {
            loaded = Loaded(lists: try file.load() ?? TransferListContent())
        } catch StoreFileError.damaged {
            loaded = Loaded(lists: TransferListContent(), damagedFile: try setAside())
        }
        hasLoaded = true
        return loaded
    }

    /// Only after `load` has succeeded, so that nothing is replaced that nobody has seen.
    public func save(_ lists: TransferListContent) throws {
        guard hasLoaded else { throw NotLoaded() }
        try file.save(lists)
    }

    private func setAside() throws -> String {
        var (name, number) = ("transfer-lists damaged.json", 2)
        while FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) {
            name = "transfer-lists damaged \(number).json"
            number += 1
        }
        try FileManager.default.moveItem(at: url, to: directory.appendingPathComponent(name))
        return name
    }
}
