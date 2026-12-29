import EngineProtocol
import VFS

/// Thrown by `ItemPerformer.perform` in the phase `start` when the name at the destination is taken and the item
/// cannot go on in this run. Not a failure.
package enum ConflictOutcome: Error, Sendable, Equatable {
    /// `canResume`: whether the item can go on from the partial data that it asks about.
    /// `isAboutOldFile`: see `JobItem.ItemConflict`.
    case ask(
        ConflictKind, source: Entry?, destination: Entry?, canResume: Bool = false, isAboutOldFile: Bool = false)
    case skip(warning: String?)
    /// Keep both: the item starts again with this path.
    case rename(to: VFSPath)
}
