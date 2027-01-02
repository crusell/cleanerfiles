import EngineProtocol
import Foundation
import VFS

/// The texts of the preview of a sync (design-spec.md section 13.2). In PaneUI because its table shows them.
public enum SyncTexts {
    /// For `SyncPlanEntry.reason`. nil for no reason, and for a code that this version does not know.
    public static func reason(_ code: String) -> String? {
        PlanReason(rawValue: code).map { reason in
            switch reason {
            case .destinationNewer: text("sync.reason.destinationNewer", "The destination is newer")
            case .destinationWasNewer:
                text("sync.reason.destinationWasNewer", "The destination is newer and is overwritten")
            case .orderUnclear: text("sync.reason.orderUnclear", "The dates do not show which is newer")
            case .containsExcluded:
                text(
                    "sync.reason.containsExcluded",
                    "The folder stays because it holds items that are skipped, for example a .DS_Store")
            case .nameEncoding:
                text("sync.reason.nameEncoding", "Stays because a name in another encoding may be the same item")
            case .linksUnsupported:
                text("sync.reason.linksUnsupported", "The other side cannot hold a symbolic link")
            case .linkTargetUnknown:
                text("sync.reason.linkTargetUnknown", "The target of the symbolic link is not known")
            case .notCopyable: text("sync.reason.notCopyable", "This kind of item cannot be copied")
            }
        }
    }

    /// Of a row that has no reason. `error` is why an unreadable item is unreadable.
    public static func difference(_ difference: SyncPlanEntry.Difference, error: VFSError? = nil) -> String {
        switch difference {
        case .identical: text("sync.difference.identical", "Identical")
        case .leftOnly: text("sync.difference.leftOnly", "Only on left")
        case .rightOnly: text("sync.difference.rightOnly", "Only on right")
        case .leftNewer: text("sync.difference.leftNewer", "Left is newer")
        case .rightNewer: text("sync.difference.rightNewer", "Right is newer")
        case .differentUndetermined:
            text("sync.difference.differentUndetermined", "Different, and neither is known to be newer")
        case .typeMismatch: text("sync.difference.typeMismatch", "Different kinds of item")
        case .caseCollision: text("sync.difference.caseCollision", "Names differ only in case or form")
        case .unreadable:
            error?.transferReason ?? text("sync.difference.unreadable", "Could not be read")
        }
    }

    /// As the pop-up of a row offers it.
    public static func choice(_ action: SyncPlanEntry.Action) -> String {
        switch action {
        case .copyToRight: text("sync.choice.copyToRight", "Copy →")
        case .copyToLeft: text("sync.choice.copyToLeft", "Copy ←")
        case .deleteLeft: text("sync.choice.deleteLeft", "Delete Left")
        case .deleteRight: text("sync.choice.deleteRight", "Delete Right")
        case .skip: text("sync.choice.skip", "Skip")
        }
    }

    static func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, bundle: .module)
    }
}
