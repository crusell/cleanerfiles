#if canImport(Darwin)
    import Foundation
    import TestSupport
    import Testing

    @Suite(.tags(.localDisk, .local), DiskImageTrait(VolumeFormat.allCases))
    struct LocalDisk_Local_DiskImages {
        @Test(arguments: VolumeFormat.allCases)
        func aFileWrittenThroughTheMountReadsBack(_ format: VolumeFormat) throws {
            let mountPoint = try #require(DiskImages.current?.mountPoints[format])
            #expect(DiskImage.isMount(mountPoint))
            let file = URL(filePath: mountPoint).appending(path: "a.txt")
            try Data("hello".utf8).write(to: file)
            #expect(try Data(contentsOf: file) == Data("hello".utf8))
        }

        @Test func aReadOnlyImageRefusesAWriteAndADetachedOneIsNoMount() async throws {
            try await DiskImage.withScratchDirectory { directory in
                let image = try await DiskImage.create(.apfs, in: directory)
                let mountPoint = try await image.attach(readOnly: true)
                let descriptor = open(mountPoint + "/a.txt", O_WRONLY | O_CREAT, 0o644)
                let code = errno
                #expect(descriptor == -1)
                #expect(code == EROFS)
                try await image.detach()
                #expect(!DiskImage.isMount(mountPoint))
            }
        }

        @Test func aTestThatThrowsLeavesNothingAttached() async throws {
            struct Failure: Error {
                let mountPoint: String
            }
            let test = try #require(Test.current)
            let failure = await #expect(throws: Failure.self) {
                try await DiskImageTrait([.apfs]).provideScope(for: test, testCase: nil) {
                    throw Failure(mountPoint: try #require(DiskImages.current?.mountPoints[.apfs]))
                }
            }
            let mountPoint = try #require(failure).mountPoint
            let directory = (mountPoint as NSString).deletingLastPathComponent
            #expect(!DiskImage.isMount(mountPoint))
            #expect(try await DiskImage.attached(under: directory).isEmpty)
            #expect(!FileManager.default.fileExists(atPath: directory))
        }

        @Test func aChildThatNeverEndsIsKilledAndTheImageDetached() async throws {
            try await DiskImage.withScratchDirectory { directory in
                let image = try await DiskImage.create(.hfsPlus, in: directory)
                let mountPoint = try await image.attach()
                #expect(try await DiskImage.attached(under: directory) == [mountPoint])
                let start = ContinuousClock.now
                let error = await #expect(throws: DiskImageError.self) {
                    try await image.touch(["/bin/sh", "-c", "exec sleep 600"], deadline: .milliseconds(200))
                }
                #expect(ContinuousClock.now - start < .seconds(30))
                #expect(error?.description.contains("privacy permission") == true)
                #expect(!DiskImage.isMount(mountPoint))
            }
        }
    }
#endif
