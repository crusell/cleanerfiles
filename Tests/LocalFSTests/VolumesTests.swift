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
                #expect(total > 0 && total <= 64 << 20)
                #expect(try #require(volume.availableCapacity) <= total)

                try await image.detach()
                _ = try await first(of: updates) { !$0.contains { $0.path == mountPoint } }
            }
        }

        @Test func aReadOnlyVolumeIsMarked() async throws {
            try await DiskImage.withScratchDirectory { directory in
                let image = try await DiskImage.create(.apfs, in: directory)
                let mountPoint = try DiskFileSystem.path(try await image.attach(readOnly: true))
                #expect(try #require(await volume(at: mountPoint)).isReadOnly)
            }
        }

        @Test func aRenameIsReported() async throws {
            try await DiskImage.withScratchDirectory { directory in
                let image = try await DiskImage.create(.apfs, in: directory)
                let mountPoint = try DiskFileSystem.path(try await image.attach())
                let updates = list.updates()
                _ = try await first(of: updates) { $0.contains { $0.path == mountPoint && $0.name == "CFMT" } }
                // The mount point is added as the last argument.
                try await image.touch(["/bin/sh", "-c", "exec /usr/sbin/diskutil rename \"$0\" CFMR"])
                _ = try await first(of: updates) { $0.contains { $0.path == mountPoint && $0.name == "CFMR" } }
            }
        }

        @Test func ejectRemovesTheVolume() async throws {
            try await DiskImage.withScratchDirectory { directory in
                let image = try await DiskImage.create(.apfs, in: directory)
                let mountPoint = try DiskFileSystem.path(try await image.attach())
                try await list.eject(try #require(await volume(at: mountPoint)))
                #expect(await volume(at: mountPoint) == nil)
            }
        }

        @Test func aVolumeInUseIsNotEjected() async throws {
            try await DiskImage.withScratchDirectory { directory in
                let image = try await DiskImage.create(.apfs, in: directory)
                let mountPath = try await image.attach()
                let mountPoint = try DiskFileSystem.path(mountPath)
                let volume = try #require(await volume(at: mountPoint))
                let descriptor = open(mountPath + "/open", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
                try #require(descriptor >= 0)
                defer { close(descriptor) }

                let error = await #expect(throws: VFSError.self) { try await list.eject(volume) }
                guard case .other(domain: "POSIX", code: Int(EBUSY), message: _) = error else {
                    Issue.record("Unexpected error: \(String(describing: error))")
                    return
                }
                #expect(await self.volume(at: mountPoint) != nil)
            }
        }

        @Test func hiddenVolumesAreLeftOut() async throws {
            try await DiskImage.withScratchDirectory { directory in
                let image = try await DiskImage.create(.apfs, in: directory)
                let mountPoint = try DiskFileSystem.path(try await image.attach())  // with -nobrowse
                #expect(await volume(at: mountPoint) != nil)
                let paths = await VolumeList().volumes().map(\.path)
                #expect(paths.contains(try DiskFileSystem.path("/")))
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

        private func expectOneTeardown(_ teardowns: Recorder<Void>) async throws {
            try await waitUntil { !teardowns.values.isEmpty }
            #expect(teardowns.values.count == 1)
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

    private func waitUntil(_ condition: @escaping @Sendable () -> Bool) async throws {
        try await withDeadline(.seconds(10)) {
            while !condition() {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }
#endif
