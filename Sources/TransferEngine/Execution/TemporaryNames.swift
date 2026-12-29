import EngineProtocol
import Foundation
import VFS

/// The names that keep an unfinished file apart from the finished one (transfers.md section 6.3).
extension FileName {
    /// `.<name>.cfmpart`, or `.cfm-<16 hex digits>.cfmpart` if that would exceed 255 bytes.
    package var partName: FileName { temporaryName(".cfmpart") }

    /// The same with `.cfmold`: the replaced file while its place is being taken.
    package var oldName: FileName { temporaryName(".cfmold") }

    /// From the bytes, because a name need not be valid UTF-8.
    private func temporaryName(_ suffix: String) -> FileName {
        var bytes = Data(".".utf8) + raw + Data(suffix.utf8)
        if bytes.count > 255 {
            // FNV-1a: the next process must find the same name, so never `Hasher`.
            let hash = raw.reduce(0xcbf2_9ce4_8422_2325 as UInt64) { ($0 ^ UInt64($1)) &* 0x0000_0100_0000_01b3 }
            let digits = String(hash, radix: 16)
            bytes = Data((".cfm-" + String(repeating: "0", count: 16 - digits.count) + digits + suffix).utf8)
        }
        return FileName(raw: bytes)
    }
}

extension TransferItem {
    /// Where nobody else may write while the item does: its target and, for a copy, the temporary names beside it. A
    /// file with such a name can be an item too.
    var writtenLocations: [Location] {
        guard let target else { return [] }
        guard isCopyOfOneEntry, let directory = target.path.parent, let name = target.path.components.last
        else { return [target] }
        let beside = [name.partName, name.oldName].compactMap { try? directory.appending($0) }
        return [target] + beside.map { Location(fileSystem: target.fileSystem, path: $0) }
    }

    var claimKeys: [ClaimKey] { writtenLocations.map(ClaimKey.init) }
}
