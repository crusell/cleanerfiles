import Foundation
import VFS

/// A saved folder sync (transfers.md section 18.2): what to compare and how, with a name. Never credentials.
public struct SyncPreset: Identifiable, Hashable, Codable, Sendable {
    /// What EngineProtocol calls SyncSpec, with the same names and the same JSON.
    public struct Spec: Hashable, Codable, Sendable {
        public enum Mode: String, Codable, Sendable { case oneWay, twoWay, mirror }
        public enum Direction: String, Codable, Sendable { case leftToRight, rightToLeft }
        public enum Comparison: String, Codable, Sendable { case sizeAndModified, sizeOnly, checksum }

        public var left: Location
        public var right: Location
        public var mode: Mode
        public var direction: Direction
        public var compareBy: Comparison
        public var exclude: [String]
        public var includeHidden: Bool
        public var trashLocalDeletions: Bool
        public var preserveModified: Bool

        public init(
            left: Location, right: Location, mode: Mode, direction: Direction, compareBy: Comparison,
            exclude: [String], includeHidden: Bool, trashLocalDeletions: Bool, preserveModified: Bool
        ) {
            self.left = left
            self.right = right
            self.mode = mode
            self.direction = direction
            self.compareBy = compareBy
            self.exclude = exclude
            self.includeHidden = includeHidden
            self.trashLocalDeletions = trashLocalDeletions
            self.preserveModified = preserveModified
        }
    }

    public let id: UUID
    public var name: String
    public var spec: Spec
    public var sortIndex: Int

    public init(id: UUID = UUID(), name: String, spec: Spec, sortIndex: Int = 0) {
        self.id = id
        self.name = name
        self.spec = spec
        self.sortIndex = sortIndex
    }
}

extension ConnectionLibrary {
    /// Creates or edits. A new one goes last.
    public func save(_ preset: SyncPreset) throws {
        if let syncPresetsProblem { throw syncPresetsProblem }
        guard preset.name.isDisplayName else { throw VFSError.nameInvalid(ConnectionField.name.rawValue) }
        try update { $0.syncPresets.upsert(preset, by: \.sortIndex) }
    }

    public func deleteSyncPreset(_ id: UUID) throws {
        if let syncPresetsProblem { throw syncPresetsProblem }
        try update { $0.syncPresets.removeAll { $0.id == id } }
    }
}
