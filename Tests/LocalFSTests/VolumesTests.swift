#if canImport(Darwin)
    import Darwin
    import Foundation
    import TestSupport
    import Testing
    import VFS

    @testable import LocalFS

    // Other programs attach and detach volumes at the same time, so each test looks only at its own mount point.
    @Suite(.tags(.localDisk, .local), .serialized)
    struct LocalDisk_Local_Volumes {
        private let list = VolumeList(includesHidden: true)

        @Test func attachingAndDetachingAreReported() async throws {
            try await DiskImage.withScratchDirectory { directory in
                let image = try await DiskImage.create(.apfs, in: directory)
                let updates = list.updates()
                let before = try await first(of: updates) { _ in true }
                #expect(!before.contains { DiskFileSystem.filePath($0.path).hasPrefix(directory) })

                let mountPoint = try DiskFileSystem.path(try await image.attach())
                let volume = try #require(
                    try await first(of: updates) { $0.contains { $0.path == mountPoint } }
                        .first { $0.path == mountPoint })
                #expect(volume.name == "CFMT")
                #expect(volume.isLocal)
                #expect(!volume.isReadOnly)
                #expect(volume.supportsCloning)
                #expect(!volume.isCaseSensitive)
                #expect(volume.uuid != nil)
                let total = try #require(volume.totalCapacity)
                #expect(total > 0 && total <= 128 << 20)
                #expect(try #require(volume.availableCapacity) <= total)

                try await image.detach()
                _ = try await first(of: updates) { !$0.contains { $0.path == mountPoint } }
            }
        }

        @Test func aReadOnlyVolumeIsMarked() async throws {
            try await withVolume(readOnly: true) { _, mountPoint in
                let volume = try #require(await volume(at: mountPoint))
                #expect(volume.isReadOnly)
            }
        }

        @Test func aRenameIsReported() async throws {
            try await withVolume { image, mountPoint in
                let updates = list.updates()
                _ = try await first(of: updates) { $0.contains { $0.path == mountPoint && $0.name == "CFMT" } }
                // The mount point is added as the last argument.
                try await image.touch(["/bin/sh", "-c", "exec /usr/sbin/diskutil rename \"$0\" CFMR"])
                _ = try await first(of: updates) { $0.contains { $0.path == mountPoint && $0.name == "CFMR" } }
            }
        }

        @Test func ejectRemovesTheVolume() async throws {
            try await withVolume { _, mountPoint in
                try await list.eject(try #require(await volume(at: mountPoint)))
                #expect(await volume(at: mountPoint) == nil)
            }
        }

        @Test func aVolumeInUseIsNotEjected() async throws {
            try await withVolume { _, mountPoint in
                let volume = try #require(await volume(at: mountPoint))
                let descriptor = open(
                    DiskFileSystem.filePath(try mountPoint.appending("open")), O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
                try #require(descriptor >= 0)
                defer { close(descriptor) }

                let error = await #expect(throws: VFSError.self) { try await list.eject(volume) }
                guard case .other(domain: "POSIX", code: Int(EBUSY), message: _) = error else {
                    Issue.record("Unexpected error: \(String(describing: error))")
                    return
                }
                await expectListed(mountPoint)
            }
        }

        @Test func hiddenVolumesAreLeftOut() async throws {
            try await withVolume { _, mountPoint in  // with -nobrowse
                await expectListed(mountPoint)
                let paths = await VolumeList().volumes().map(\.path)
                #expect(paths.contains(.root))
                #expect(!paths.contains(mountPoint))
            }
        }

        @Test func aDroppedStreamIsTornDown() async throws {
            let teardowns = Recorder<Void>()
            _ = VolumeList(includesHidden: true, onTeardown: { teardowns.append(()) }).updates()
            try await expectOneTeardown(teardowns)
        }

        @Test func aCancelledConsumerTearsDown() async throws {
            let teardowns = Recorder<Void>()
            let received = Recorder<[Volume]>()
            let updates = VolumeList(includesHidden: true, onTeardown: { teardowns.append(()) }).updates()
            let consumer = Task {
                for await volumes in updates { received.append(volumes) }
            }
            defer { consumer.cancel() }
            try await waitUntil { !received.values.isEmpty }
            #expect(teardowns.values.isEmpty)
            consumer.cancel()
            try await expectOneTeardown(teardowns)
            // Not torn down because the stream was dropped.
            withExtendedLifetime(updates) {}
        }

        private func volume(at mountPoint: VFSPath) async -> Volume? {
            await list.volumes().first { $0.path == mountPoint }
        }

        /// Seen to fail three times on a busy Mac, when the list still came from `FileManager.mountedVolumeURLs`. If it
        /// fails again, the message tells where the volume was lost.
        private func expectListed(_ mountPoint: VFSPath) async {
            guard await volume(at: mountPoint) == nil else { return }
            let path = DiskFileSystem.filePath(mountPoint)
            let facts = Result { try URL(filePath: path).resourceValues(forKeys: [.volumeUUIDStringKey]) }
            let isListedAgain = await volume(at: mountPoint) != nil
            Issue.record(
                """
                The volume is not in the list. Mounted: \(DiskImage.isMount(path)), its facts: \(facts), in the list \
                when read again: \(isListedAgain)
                """)
        }

        /// Runs `body` with a volume of its own, and detaches it.
        private func withVolume(
            readOnly: Bool = false, _ body: @Sendable (_ image: DiskImage, _ mountPoint: VFSPath) async throws -> Void
        ) async throws {
            try await DiskImage.withScratchDirectory { directory in
                let image = try await DiskImage.create(.apfs, in: directory)
                try await body(image, try DiskFileSystem.path(try await image.attach(readOnly: readOnly)))
            }
        }
    }

    /// The next list that fits.
    private func first(
        of updates: AsyncStream<[Volume]>, where fits: @escaping @Sendable ([Volume]) -> Bool
    ) async throws -> [Volume] {
        try await withDeadline(.seconds(10)) {
            for await volumes in updates where fits(volumes) { return volumes }
            throw CancellationError()
        }
    }
#endif
