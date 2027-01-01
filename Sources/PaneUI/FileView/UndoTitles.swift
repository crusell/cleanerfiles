import AppCore
import Foundation

extension UndoDirection {
    init?(_ command: Command) {
        switch command {
        case .undo: self = .undo
        case .redo: self = .redo
        default: return nil
        }
    }

    /// Of the item in the Edit menu, such as "Undo Move of 3 Items".
    func title(_ offer: UndoOffer?) -> String {
        guard let offer else {
            return self == .undo
                ? String(localized: "undo.title", bundle: .module) : String(localized: "redo.title", bundle: .module)
        }
        let count = offer.count
        return switch (self, offer.kind) {
        case (.undo, .move): String(localized: "undo.title.move \(count)", bundle: .module)
        case (.undo, .rename): String(localized: "undo.title.rename \(count)", bundle: .module)
        case (.undo, .trash): String(localized: "undo.title.trash \(count)", bundle: .module)
        case (.redo, .move): String(localized: "redo.title.move \(count)", bundle: .module)
        case (.redo, .rename): String(localized: "redo.title.rename \(count)", bundle: .module)
        case (.redo, .trash): String(localized: "redo.title.trash \(count)", bundle: .module)
        }
    }
}
