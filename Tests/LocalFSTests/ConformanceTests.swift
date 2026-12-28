#if canImport(Darwin)
    import Foundation
    import TestSupport
    import Testing
    import VFS

    @testable import LocalFS

    /// Every check of `testing.md` section 4.2 on a disk image of each format, with `LocalFS` as the only writer.
    /// Serialised, because some checks demand a return within a second.
    @Suite(
        .serialized, .tags(.localDisk, .local),
        // exFAT needs the room: each of the 5,000 seed files can get a "._" companion. The images are sparse.
        DiskImageTrait(VolumeFormat.allCases, size: "256m"), ConformanceVolumesTrait())
    struct LocalDisk_Local_Conformance {
        static let ids = Conformance.checks.map(\.id)

        /// The checks that a volume of the format has nothing to run for, with the reason that each gives.
        static func skips(_ format: VolumeFormat) -> [String: String] {
            var skips = [
                "C34": "the file system is writable",
                "C45": "the sink does not publish atomically, so C18 applies",
                "C46": "nothing to connect to",
            ]
            if format == .exFAT {
                skips["C09"] = "no symlinks"
                skips["C25"] = "no symlinks"
                skips["C35"] = "no permissions"
            }
            return skips
        }

        @Test(arguments: VolumeFormat.allCases, ids)
        func check(_ format: VolumeFormat, _ id: String) async throws {
            let check = try #require(Conformance.checks.first { $0.id == id })
            let subject = try Self.subject(format)
            // C30 moves a file to the Trash, which must be that of a test image.
            try requireOnTestImage(subject.scratch)
            let expected = Self.skips(format)[id].map { ConformanceOutcome.skipped($0) } ?? .passed
            #expect(await check.verify(subject) == expected)
        }

        @Test func everyCheckIsListed() {
            #expect(Self.ids == (1...46).map { String(format: "C%02d", $0) })
        }

        private static func subject(_ format: VolumeFormat) throws -> ConformanceSubject {
            var subject = try #require(ConformanceVolumes.current?.trees[format]).subject(.bulk)
            subject.name = "LocalFS on \(format)"
            // HFS+ stores names decomposed, and exFAT lists them so.
            if format == .hfsPlus || format == .exFAT {
                subject.normalise = { FileName(raw: Data($0.display.decomposedStringWithCanonicalMapping.utf8)) }
            }
            // Where an extended attribute cannot be stored, it becomes a file of its own. The seed has one such file;
            // whether a new file gets one depends on the program that runs the tests.
            if format == .exFAT {
                subject.isCompanion = { $0.isHidden && $0.name.raw.starts(with: Data("._".utf8)) }
            }
            return subject
        }
    }

    /// The tree on each of the images of the suite.
    private struct ConformanceVolumes: Sendable {
        let trees: [VolumeFormat: ConformanceTree]

        @TaskLocal static var current: ConformanceVolumes?
    }

    /// Builds one tree on each image before the suite, and restores the permissions afterwards. The trees go with the
    /// images.
    private struct ConformanceVolumesTrait: SuiteTrait, TestScoping {
        var isRecursive: Bool { false }

        func provideScope(
            for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
        ) async throws {
            let images = try #require(DiskImages.current)
            var trees: [VolumeFormat: ConformanceTree] = [:]
            for (format, mountPoint) in images.mountPoints {
                let hasBoth = format != .exFAT
                trees[format] = ConformanceTree(
                    directory: try DiskFileSystem.path(mountPoint).appending("conformance"), symlinks: hasBoth,
                    permissions: hasBoth)
            }
            let built = trees
            try await withCleanup {
                for tree in built.values {
                    try await tree.build()
                }
                let seed = try #require(built[.exFAT]).directory.appending("seed")
                try setAttribute("org.crusell.cleanerfiles.test", Data("x".utf8), on: seed.appending("size-1"))
                try #require(itemExists(try seed.appending("._size-1")))
                try await ConformanceVolumes.$current.withValue(ConformanceVolumes(trees: built)) {
                    try await function()
                }
            } cleanup: {
                for tree in built.values where tree.permissions {
                    try tree.restoreModes()
                }
            }
        }
    }
#endif
