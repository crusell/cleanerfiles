import ConnectionStore
import EngineProtocol
import Foundation
import VFS

public enum SyncSide: CaseIterable, Sendable { case left, right }

/// The fields of the setup step (design-spec section 13.1).
public struct SyncSetup: Equatable, Sendable {
    public var left: Location
    public var right: Location
    public var mode = SyncSpec.Mode.oneWay
    public var direction = SyncSpec.Direction.leftToRight
    public var compareBy = SyncSpec.Comparison.sizeAndModified
    /// Patterns, with a comma between them.
    public var exclude = ".DS_Store, .git, node_modules, *.tmp"
    public var includeHidden = true
    public var trashLocalDeletions = true
    public var preserveModified = true

    public init(left: Location, right: Location) {
        self.left = left
        self.right = right
    }

    public init(_ spec: SyncSpec) {
        left = spec.left
        right = spec.right
        mode = spec.mode
        direction = spec.direction
        compareBy = spec.compareBy
        exclude = spec.exclude.joined(separator: ", ")
        includeHidden = spec.includeHidden
        trashLocalDeletions = spec.trashLocalDeletions
        preserveModified = spec.preserveModified
    }

    public var spec: SyncSpec {
        SyncSpec(
            left: left, right: right, mode: mode, direction: direction, compareBy: compareBy,
            exclude: exclude.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty },
            includeHidden: includeHidden, trashLocalDeletions: trashLocalDeletions, preserveModified: preserveModified)
    }

    subscript(side: SyncSide) -> Location {
        switch side {
        case .left: left
        case .right: right
        }
    }
}

// ConnectionStore cannot import EngineProtocol, so a preset has a type of its own with the same JSON.

extension SyncSpec {
    public init(_ preset: SyncPreset.Spec) {
        let mode: Mode =
            switch preset.mode {
            case .oneWay: .oneWay
            case .twoWay: .twoWay
            case .mirror: .mirror
            }
        let direction: Direction =
            switch preset.direction {
            case .leftToRight: .leftToRight
            case .rightToLeft: .rightToLeft
            }
        let compareBy: Comparison =
            switch preset.compareBy {
            case .sizeAndModified: .sizeAndModified
            case .sizeOnly: .sizeOnly
            case .checksum: .checksum
            }
        self.init(
            left: preset.left, right: preset.right, mode: mode, direction: direction, compareBy: compareBy,
            exclude: preset.exclude, includeHidden: preset.includeHidden,
            trashLocalDeletions: preset.trashLocalDeletions,
            preserveModified: preset.preserveModified)
    }
}

extension SyncPreset.Spec {
    public init(_ spec: SyncSpec) {
        let mode: Mode =
            switch spec.mode {
            case .oneWay: .oneWay
            case .twoWay: .twoWay
            case .mirror: .mirror
            }
        let direction: Direction =
            switch spec.direction {
            case .leftToRight: .leftToRight
            case .rightToLeft: .rightToLeft
            }
        let compareBy: Comparison =
            switch spec.compareBy {
            case .sizeAndModified: .sizeAndModified
            case .sizeOnly: .sizeOnly
            case .checksum: .checksum
            }
        self.init(
            left: spec.left, right: spec.right, mode: mode, direction: direction, compareBy: compareBy,
            exclude: spec.exclude, includeHidden: spec.includeHidden, trashLocalDeletions: spec.trashLocalDeletions,
            preserveModified: spec.preserveModified)
    }
}
