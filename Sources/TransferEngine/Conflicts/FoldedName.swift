import Foundation
import VFS

/// Equal for names that differ only in case or in Unicode form. A name that is not valid UTF-8 equals only itself.
package struct FoldedName: Hashable, Sendable {
    private enum Key: Hashable, Sendable {
        case text(String)
        case bytes(Data)
    }

    private let key: Key

    package init(_ name: FileName) {
        if let text = String(validating: name.raw, as: UTF8.self) {
            // `String` compares by canonical equivalence, so the form needs no more than this.
            key = .text(text.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: nil))
        } else {
            key = .bytes(name.raw)
        }
    }
}

extension FileName {
    /// Equal but for the Unicode form.
    package func isEquivalent(to other: FileName) -> Bool {
        guard let mine = String(validating: raw, as: UTF8.self),
            let theirs = String(validating: other.raw, as: UTF8.self)
        else { return self == other }
        return mine == theirs
    }
}
