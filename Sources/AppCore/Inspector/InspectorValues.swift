import EngineProtocol
import VFS

/// One item, or the folder of the tab, whose entry is nil until it has been read.
public struct InspectorItem: Equatable, Sendable {
    public let location: Location
    public let entry: Entry?
    /// The path names a symlink, also when `entry` is that of the folder it leads to.
    public var isLink = false
}

/// Several items together.
public struct InspectorSummary: Equatable, Sendable {
    public var count: Int { locations.count }
    let locations: [Location]
    /// nil when no file has a known size.
    let fileBytes: UInt64?
    /// Those whose sizes have to be calculated.
    let folders: [Location]
    /// nil when they differ or one is not known.
    let mode: UInt16?
    public let hasPermissions: Bool
    let isLocked: Bool?
    let hasLinks: Bool

    /// nil when none of them is listed: names can be selected before their rows are there. Results are read from
    /// `results`, because nothing keeps their rows fresh.
    @concurrent static func of(
        _ rows: ListingRows, _ names: Set<FileName>, in folder: Location, results: (any FileSystem)?
    ) async -> InspectorSummary? {
        let selected = Set(names.compactMap { rows.indexByName[$0] })
        var bytes: UInt64?
        var (locations, folders): ([Location], [Location]) = ([], [])
        var modes: Set<UInt16?> = []
        var locks: Set<Bool> = []
        var hasLinks = false
        for index in rows.order where selected.contains(index) {
            if Task.isCancelled { return nil }
            var entry = rows.entries[Int(index)]
            guard let path = folder.path.item(entry.name, isResult: results != nil) else { continue }
            if let now = try? await results?.stat(path, followSymlinks: false) { entry = now }
            let location = Location(fileSystem: folder.fileSystem, path: path)
            locations.append(location)
            if entry.kind == .directory {
                folders.append(location)
            } else if let size = entry.size {
                bytes = (bytes ?? 0).addingClamped(size)
            }
            modes.insert(entry.permissions?.mode)
            locks.insert(entry.isLocked)
            if entry.kind == .symlink { hasLinks = true }
        }
        guard !locations.isEmpty else { return nil }
        return InspectorSummary(
            locations: locations, fileBytes: bytes, folders: folders, mode: modes.count == 1 ? modes.first ?? nil : nil,
            hasPermissions: modes != [nil], isLocked: locks.count == 1 ? locks.first : nil, hasLinks: hasLinks)
    }
}

public enum InspectorField: Hashable, Sendable {
    case permissions, locked, tags
}

public struct InspectorFailure: Equatable, Sendable {
    /// nil when the job gave no reason.
    public let error: VFSError?
}

/// What one of the three may do with an item, apart from executing it.
public enum InspectorAccess: CaseIterable, Sendable {
    case readAndWrite, readOnly, writeOnly, none

    public enum Who: CaseIterable, Sendable {
        case owner, group, everyone

        fileprivate var shift: UInt16 {
            switch self {
            case .owner: 6
            case .group: 3
            case .everyone: 0
            }
        }
    }

    private var bits: UInt16 {
        switch self {
        case .readAndWrite: 0o6
        case .readOnly: 0o4
        case .writeOnly: 0o2
        case .none: 0
        }
    }

    public init(_ mode: UInt16, for who: Who) {
        let bits = mode >> who.shift & 0o6
        self = Self.allCases.first { $0.bits == bits } ?? .none
    }

    func applied(to mode: UInt16, for who: Who) -> UInt16 {
        mode & ~(0o6 << who.shift) | bits << who.shift
    }
}

/// The size of a folder, kept for the session.
enum FolderSize: Equatable, Sendable {
    /// The running total; nil before the first one and while the folder waits for its turn.
    case measuring(TreeSize?)
    case known(TreeSize)
    /// Something has changed while it was measured.
    case outdated(TreeSize)
    case failed(VFSError)
}

public struct InspectorSize: Equatable, Sendable {
    /// nil when nothing is known.
    public internal(set) var bytes: UInt64?
    /// What the folders contain.
    public internal(set) var items: Int?
    /// Some folder could not be read.
    public internal(set) var isAtLeast = false
    public internal(set) var isCalculating = false
    public internal(set) var canCalculate: Bool
    public internal(set) var error: VFSError?

    init(bytes: UInt64?, canCalculate: Bool) {
        self.bytes = bytes
        self.canCalculate = canCalculate
    }

    mutating func add(_ size: TreeSize?) {
        guard let size else { return }
        bytes = (bytes ?? 0).addingClamped(size.bytes)
        items = (items ?? 0) + size.items
        if size.unreadableDirectories > 0 { isAtLeast = true }
    }
}

extension UInt64 {
    fileprivate func addingClamped(_ other: UInt64) -> UInt64 {
        let (sum, overflow) = addingReportingOverflow(other)
        return overflow ? .max : sum
    }
}
