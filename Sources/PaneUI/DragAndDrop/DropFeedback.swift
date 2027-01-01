import AppCore
import Foundation

/// What the status bar says while a drag hovers (design-spec.md section 8.3).
enum DropFeedback: Equatable {
    case accepted(FileOperation, count: Int, folder: String)
    case refused(DropRefusal)
    /// The drop is taken, and answered with the alert that says why nothing was moved.
    case moveNeedsOneVolume

    func text(locale: Locale = .current) -> String {
        func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
            String(localized: key, defaultValue: value, bundle: .module, locale: locale)
        }
        return switch self {
        case .accepted(.copy, let count, let folder):
            text("pane.status.drop.copy", "Copy \(count) items to “\(VisibleName.isolated(folder))”")
        case .accepted(.move, let count, let folder):
            text("pane.status.drop.move", "Move \(count) items to “\(VisibleName.isolated(folder))”")
        case .accepted(.link, let count, let folder):
            text("pane.status.drop.link", "Make \(count) links in “\(VisibleName.isolated(folder))”")
        case .moveNeedsOneVolume:
            text("pane.status.drop.moveNeedsOneVolume", "Items can’t be moved to another volume yet")
        case .refused(.readOnly): text("pane.status.drop.readOnly", "This folder is read-only")
        case .refused(.notConnected):
            text("pane.status.drop.notConnected", "The server of this folder is not connected")
        case .refused(.alreadyThere): text("pane.status.drop.alreadyThere", "Already in this folder")
        case .refused(.intoItself): text("pane.status.drop.intoItself", "A folder cannot be put into itself")
        case .refused(.notAllowedBySource):
            text("pane.status.drop.notAllowedBySource", "The app that the items come from does not allow this")
        case .refused(.notAvailable): text("pane.status.drop.notAvailable", "These items cannot be dropped here")
        }
    }
}
