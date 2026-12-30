import Foundation
import TestSupport
import Testing
import VFS

@testable import SFTPBackend

@Suite(.tags(.unit, .security), .timeLimit(.minutes(1)))
struct Unit_Security_ListingTraversal {
    private static let unsafe: [[UInt8]] = [
        [], bytes("a/b"), bytes("/etc/passwd"), bytes("../x"), bytes("/"), [0], [0x61, 0, 0x62],
    ]

    @Test func unsafeNamesAreDroppedAndCounted() async throws {
        let setup = try await MappingSetup()
        let folder = try VFSPath.root.appending("folder")
        setup.server.putFolder(folder.sftpBytes)
        setup.answerListing(
            with: ([bytes("."), bytes(".."), bytes("good")] + Self.unsafe + [bytes("...")]).map(entry))
        let listing = setup.listing(folder)
        var paths: [VFSPath] = []
        for try await batch in listing.entries {
            for entry in batch { paths.append(try folder.appending(entry.name)) }
        }
        #expect(paths.map(\.sftpBytes) == [bytes("/folder/good"), bytes("/folder/...")])
        #expect(paths.allSatisfy { $0.parent == folder })
        #expect(await listing.unsafeNames == Self.unsafe.count)
        #expect(await listing.folderEntries == 2)
        // Once, with the number and without a name.
        #expect(setup.lines.values.count == 1)
        #expect(setup.warnings == ["Left 7 names out of a listing that no path can hold"])
    }

    /// Every server sends both in every listing.
    @Test func theFolderItselfAndTheOneAboveAreNotWorthAWarning() async throws {
        let setup = try await MappingSetup()
        setup.answerListing(with: [bytes("."), bytes("..")].map(entry))
        let listing = setup.listing(.root)
        for try await _ in listing.entries { Issue.record("a batch without an entry") }
        #expect(await listing.unsafeNames == 0)
        #expect(await listing.folderEntries == 2)
        #expect(setup.lines.values.isEmpty)
    }

    /// A target is data and is never resolved.
    @Test func theTargetOfALinkIsNotChecked() async throws {
        let setup = try await MappingSetup()
        setup.server.putLink(bytes("/link"), to: "../../etc")
        let entry = try await setup.fileSystem.stat(VFSPath.root.appending("link"), followSymlinks: false)
        #expect(entry.symlinkTarget == "../../etc")
    }
}

private func entry(_ name: [UInt8]) -> SFTPName {
    SFTPName(filename: name, longname: [], attributes: SFTPAttributes(permissions: 0o100644))
}
