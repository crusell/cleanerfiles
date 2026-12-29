import Foundation
import VFS

/// The names that keep both gives (transfers.md section 9.1).
package enum KeepBoth {
    package static let numbers = 2...9_999
}

/// Kept together as one extension.
private let doubleExtensions = [".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst"].map { [UInt8]($0.utf8) }

extension FileName {
    /// `name 2.ext`: the number goes before the extension, which is never the whole name.
    package func numbered(_ number: Int) -> FileName {
        let bytes = [UInt8](raw)
        let dot = UInt8(ascii: ".")

        // The length and the number of dots of the extension, with its leading dot.
        var length = 0
        var dots = 0
        let double = doubleExtensions.first { suffix in
            bytes.count > suffix.count
                && bytes.suffix(suffix.count).map { (65...90).contains($0) ? $0 + 32 : $0 } == suffix
        }
        if let double {
            (length, dots) = (double.count, 2)
        } else if let last = bytes.lastIndex(of: dot), last > 0, last < bytes.count - 1 {
            (length, dots) = (bytes.count - last, 1)
        }

        let insert = " \(number)"
        var numbered = bytes
        numbered.insert(contentsOf: insert.utf8, at: bytes.count - length)

        // The display can come from another encoding than UTF-8, so it is split at its own dots.
        var scalars = display.unicodeScalars
        var split = scalars.endIndex
        while dots > 0, let index = scalars[..<split].lastIndex(of: ".") {
            split = index
            dots -= 1
        }
        scalars.insert(contentsOf: insert.unicodeScalars, at: dots == 0 ? split : scalars.endIndex)

        return FileName(raw: Data(numbered), display: String(scalars))
    }
}
