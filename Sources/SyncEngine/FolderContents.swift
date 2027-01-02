import EngineProtocol
import VFS

/// Counts what is below `root`. The only place where this is counted: the plan and the check before the execution must
/// agree.
///
/// `list` reads one directory (`ComparedSide.list` has the rules for bad names and for a name that is listed twice).
/// `visit` gets each directory with what the exclusions leave of it, `root` first. Names are those of that side below the
/// root of the sync.
func folderContents(
    of root: [FileName], exclusions: Exclusions,
    list: ([FileName]) async throws -> [Entry],
    visit: (_ directory: [FileName], _ entries: [Entry]) -> Void = { _, _ in }
) async throws -> SyncPlanEntry.Contents {
    var contents = SyncPlanEntry.Contents()
    var waiting = [root]
    while let directory = waiting.popLast() {
        let listed = try await list(directory)
        let entries = listed.filter { !exclusions.excludes($0, in: directory) }
        contents.excluded += listed.count - entries.count
        visit(directory, entries)
        for entry in entries {
            contents.items += 1
            switch entry.kind {
            case .file:
                if let size = entry.size {
                    // A server can send any size.
                    let (sum, isTooMuch) = contents.bytes.addingReportingOverflow(size)
                    contents.bytes = isTooMuch ? .max : sum
                }
                if let modified = entry.modified, modified.isLater(than: contents.newest) {
                    contents.newest = modified
                }
            case .directory: waiting.append(directory + [entry.name])
            case .symlink, .other: break
            }
        }
    }
    return contents
}

extension Timestamp {
    /// By the value alone. All of them come from one side.
    fileprivate func isLater(than other: Timestamp?) -> Bool {
        guard let other else { return true }
        return (seconds, nanoseconds) > (other.seconds, other.nanoseconds)
    }
}

/// Changes with the name, the kind, the size, the time and the link target of anything in a folder, in whatever order it
/// is listed: also where the counts stay the same, as for a file that was renamed. Goes through the journal, so the
/// result for the same items must never depend on the process.
struct FolderDigest {
    private(set) var value: UInt64 = 0

    /// `directory` is below the folder.
    mutating func add(_ entries: [Entry], in directory: ArraySlice<FileName>) {
        var start = ItemHash()
        for name in directory { start.add(name.raw) }
        for entry in entries {
            var hash = start
            hash.add(entry.name.raw)
            hash.add(Array(entry.kind.rawValue.utf8))
            // The size and the time of a directory change with what is in it, which is here itself.
            if entry.kind != .directory {
                hash.add(entry.size)
                hash.add(entry.modified.map { UInt64(bitPattern: $0.seconds) })
                hash.add(entry.modified.map { UInt64($0.nanoseconds.magnitude) })
                hash.add(Array((entry.symlinkTarget ?? "").utf8))
            }
            value &+= hash.mixed
        }
    }

    /// FNV-1a.
    private struct ItemHash {
        private var state: UInt64 = 0xcbf2_9ce4_8422_2325

        private mutating func add(byte: UInt8) { state = (state ^ UInt64(byte)) &* 0x100_0000_01b3 }

        mutating func add(_ number: UInt64?) {
            add(byte: number == nil ? 0 : 1)
            for shift in stride(from: 0, to: 64, by: 8) { add(byte: UInt8(truncatingIfNeeded: (number ?? 0) >> shift)) }
        }

        /// With the length, so that two names are never one.
        mutating func add(_ bytes: some Collection<UInt8>) {
            add(UInt64(bytes.count))
            for byte in bytes { add(byte: byte) }
        }

        /// The sum of plain FNV-1a values can stay the same when two items change places.
        var mixed: UInt64 {
            var value = state
            value = (value ^ (value >> 33)) &* 0xff51_afd7_ed55_8ccd
            value = (value ^ (value >> 33)) &* 0xc4ce_b9fe_1a85_ec53
            return value ^ (value >> 33)
        }
    }
}
