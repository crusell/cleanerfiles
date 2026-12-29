#if canImport(Darwin)
    import Foundation
    import Testing
    import VFS

    // Sparse disk images for the LocalDisk tier (testing.md section 11). Only what these helpers attached is ever
    // detached.

    package enum VolumeFormat: String, CaseIterable, Sendable {
        case apfs = "APFS"
        case apfsCaseSensitive = "Case-sensitive APFS"
        case hfsPlus = "HFS+J"
        case exFAT = "ExFAT"
    }

    package struct DiskImageError: Error, CustomStringConvertible {
        package let description: String
    }

    package struct DiskImage: Sendable {
        private let file: String
        private let mountPoint: String

        /// A sparse image in `directory`, not attached. `size` is passed to `hdiutil -size`.
        package static func create(_ format: VolumeFormat, in directory: String, size: String = "128m") async throws
            -> DiskImage
        {
            let base = "\(directory)/cfm-\(format)-\(UUID().uuidString)"
            // `-ov` for the file that a failed attempt may leave.
            try await hdiutilWhenFree([
                "create", "-size", size, "-fs", format.rawValue, "-volname", "CFMT", "-type", "SPARSE",
                "-nospotlight", "-ov", base,
            ])
            return DiskImage(file: base + ".sparseimage", mountPoint: base + ".mnt")
        }

        /// Attaches the image, checks that the volume can be read and returns the mount point.
        package func attach(readOnly: Bool = false) async throws -> String {
            try await Self.hdiutil(
                ["attach", "-nobrowse", "-mountpoint", mountPoint] + (readOnly ? ["-readonly"] : []) + [file])
            try await touch()
            return mountPoint
        }

        /// With `force` the volume is taken away at once, also while it is in use.
        package func detach(force: Bool = false) async throws {
            try await Self.detach(mountPoint, force: force)
        }

        /// The first access to a new volume can wait for a privacy dialog that nobody answers, so a child process does
        /// it and is killed at the deadline. `command` gets the mount point as its last argument. A volume that cannot
        /// be read is detached.
        package func touch(_ command: [String] = ["/bin/ls", "-a"], deadline: Duration = .seconds(60)) async throws {
            do {
                try await Self.run(command[0], Array(command.dropFirst()) + [mountPoint], deadline: deadline)
            } catch {
                try? await detach()
                throw DiskImageError(
                    description: "The volume at \(mountPoint) could not be read and may need a privacy permission. "
                        + "\(error)")
            }
        }

        /// Runs `body` with a directory of its own for images. Afterwards, also when `body` throws, everything that
        /// was attached from the directory is detached and the directory is removed.
        package static func withScratchDirectory(_ body: @Sendable (String) async throws -> Void) async throws {
            let url = FileManager.default.temporaryDirectory.appending(path: "cfm-images-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            // hdiutil reports resolved paths, and the temporary directory is behind a symlink.
            let directory = try url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath ?? url.path
            try await withCleanup {
                try await body(directory)
            } cleanup: {
                // From the file system, because the list of hdiutil can be incomplete while other images, also those
                // of other programs, are being attached or detached.
                for name in try FileManager.default.contentsOfDirectory(atPath: directory)
                where isMount("\(directory)/\(name)") {
                    try await detach("\(directory)/\(name)")
                }
                // What is attached but not mounted.
                for target in try await attached(under: directory) {
                    try await detach(target)
                }
                // Not reached when a detach fails: removing the directory would delete inside a mounted volume.
                try FileManager.default.removeItem(atPath: directory)
            }
        }

        /// What to detach for each attached image whose file is in `directory`: its mount point, or its whole device
        /// when nothing of it is mounted.
        package static func attached(under directory: String) async throws -> [String] {
            struct Info: Decodable {
                struct Image: Decodable {
                    struct Entity: Decodable {
                        let device: String?  // nil while the image is being attached
                        let mountPoint: String?

                        enum CodingKeys: String, CodingKey {
                            case device = "dev-entry"
                            case mountPoint = "mount-point"
                        }
                    }
                    let path: String
                    let entities: [Entity]?  // nil while the image is being attached, also by another program

                    enum CodingKeys: String, CodingKey {
                        case path = "image-path"
                        case entities = "system-entities"
                    }
                }
                let images: [Image]
            }
            let info = try PropertyListDecoder().decode(Info.self, from: try await hdiutil(["info", "-plist"]))
            return info.images.filter { $0.path.hasPrefix(directory + "/") }.compactMap { image in
                let entities = image.entities ?? []
                return entities.lazy.compactMap(\.mountPoint).first
                    // The shortest, lowest name is the image's own disk, not a partition or an APFS container.
                    ?? entities.compactMap(\.device).min { ($0.count, $0) < ($1.count, $1) }
            }
        }

        /// A mount point is on another device than the directory that holds it.
        package static func isMount(_ path: String) -> Bool {
            func device(_ path: String) -> Int? {
                (try? FileManager.default.attributesOfItem(atPath: path))?[.systemNumber] as? Int
            }
            guard let own = device(path) else { return false }
            return own != device((path as NSString).deletingLastPathComponent)
        }

        /// On a busy machine hdiutil can report an error although the volume is gone, so what is left decides.
        private static func detach(_ target: String, force: Bool = false) async throws {
            let isAttached = {
                target.hasPrefix("/dev/") ? FileManager.default.fileExists(atPath: target) : isMount(target)
            }
            do {
                try await hdiutil(["detach"] + (force ? ["-force"] : []) + [target])
            } catch {
                guard isAttached() else { return }
                do {
                    try await hdiutilWhenFree(["detach", "-force", target])
                } catch {
                    if isAttached() { throw error }
                }
            }
        }

        /// Tries again for up to a minute while the disk system is busy with other images, as it is on a CI runner.
        private static func hdiutilWhenFree(_ arguments: [String]) async throws {
            let limit = ContinuousClock.now + .seconds(60)
            while true {
                do {
                    try await hdiutil(arguments)
                    return
                } catch let error as DiskImageError
                    where error.description.contains("Resource busy") && ContinuousClock.now < limit
                {
                    try await Task.sleep(for: .seconds(1))
                }
            }
        }

        @discardableResult
        private static func hdiutil(_ arguments: [String]) async throws -> Data {
            try await run("/usr/bin/hdiutil", arguments, deadline: .seconds(180))
        }

        /// Runs a program without holding a thread of the shared pool, kills it at the deadline and returns its
        /// standard output. The output goes to files, so that no pipe can fill up or stay open.
        @discardableResult
        private static func run(_ program: String, _ arguments: [String], deadline: Duration) async throws -> Data {
            let base = FileManager.default.temporaryDirectory.appending(path: "cfm-run-\(UUID().uuidString)").path
            let files = [base + ".out", base + ".err"]
            defer {
                for file in files {
                    try? FileManager.default.removeItem(atPath: file)
                }
            }
            let handles = try files.map { file in
                guard FileManager.default.createFile(atPath: file, contents: nil),
                    let handle = FileHandle(forWritingAtPath: file)
                else { throw DiskImageError(description: "Cannot write \(file)") }
                return handle
            }
            defer {
                for handle in handles {
                    try? handle.close()
                }
            }

            let process = Process()
            process.executableURL = URL(filePath: program)
            process.arguments = arguments
            process.standardOutput = handles[0]
            process.standardError = handles[1]
            let (exit, continuation) = AsyncStream.makeStream(of: Void.self)
            process.terminationHandler = { _ in continuation.finish() }
            try process.run()
            let identifier = process.processIdentifier
            let killer = Task {
                try await Task.sleep(for: deadline)
                kill(identifier, SIGKILL)
            }
            // A task of its own: a cancelled test still waits for the program to end.
            await Task { for await _ in exit {} }.value
            killer.cancel()

            let output = try Data(contentsOf: URL(filePath: files[0]))
            guard process.terminationReason == .exit, process.terminationStatus == 0 else {
                let errors = try Data(contentsOf: URL(filePath: files[1]))
                let how = process.terminationReason == .exit ? "status" : "signal"
                throw DiskImageError(
                    description: "\(program) \(arguments.joined(separator: " ")) ended with \(how) "
                        + "\(process.terminationStatus): \(String(decoding: output + errors, as: UTF8.self))")
            }
            return output
        }
    }

    /// Fails when the item is not on a test image: an item of the startup volume would go to the user's own Trash. For
    /// an item that does not exist, the folder answers.
    package func requireOnTestImage(_ path: VFSPath) throws {
        var home = stat()
        try #require(lstat(NSHomeDirectory(), &home) == 0)
        var item = stat()
        if lstat(DiskFileSystem.filePath(path), &item) != 0 {
            try #require(errno == ENOENT)
            try #require(lstat(DiskFileSystem.filePath(try #require(path.parent)), &item) == 0)
        }
        try #require(item.st_dev != home.st_dev)
        try #require(DiskFileSystem.filePath(path).contains("/cfm-images-"))
    }

    /// The volumes that `DiskImageTrait` attached for the running suite.
    package struct DiskImages: Sendable {
        package let mountPoints: [VolumeFormat: String]

        @TaskLocal package static var current: DiskImages?
    }

    /// Creates and attaches one image of each format before a suite, and detaches them afterwards.
    package struct DiskImageTrait: SuiteTrait, TestScoping {
        private let formats: [VolumeFormat]
        private let size: String

        package init(_ formats: [VolumeFormat], size: String = "128m") {
            self.formats = formats
            self.size = size
        }

        /// The images are shared by the tests of the suite.
        package var isRecursive: Bool { false }

        package func provideScope(
            for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
        ) async throws {
            try await DiskImage.withScratchDirectory { directory in
                var mountPoints: [VolumeFormat: String] = [:]
                for format in formats {
                    mountPoints[format] = try await DiskImage.create(format, in: directory, size: size).attach()
                }
                try await DiskImages.$current.withValue(DiskImages(mountPoints: mountPoints)) {
                    try await function()
                }
            }
        }
    }
#endif
