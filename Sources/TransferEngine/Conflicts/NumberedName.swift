import Foundation
import VFS

/// The names that keep both gives (transfers.md section 9.1).
package enum KeepBoth {
    package static let numbers = 2...9_999
    /// What the common file systems take, in bytes.
    static let longestName = 255
}

/// Kept together as one extension.
private let doubleExtensions = [".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst"].map { [UInt8]($0.utf8) }

extension FileName {
    /// `name 2.ext`: the number goes before the extension, which is never the whole name. A name that gets too long
    /// loses the end of the part before the number.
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
        if bytes.count + insert.utf8.count > KeepBoth.longestName {
            // Of an extension that leaves no room for a character, the end goes instead.
            if length + insert.utf8.count + 4 > KeepBoth.longestName { length = 0 }
            let longest = KeepBoth.longestName - insert.utf8.count - length
            // Not in the middle of a character of UTF-8, which has at most 4 bytes.
            var cut = longest
            while cut > longest - 4, bytes[cut] & 0xC0 == 0x80 { cut -= 1 }
            return FileName(raw: Data(bytes[..<cut] + Array(insert.utf8) + bytes.suffix(length)))
        }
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
