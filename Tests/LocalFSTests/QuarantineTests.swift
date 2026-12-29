#if canImport(Darwin)
    import CoreServices
    import Darwin
    import EngineProtocol
    import Foundation
    import InMemoryFS
    import TestSupport
    import Testing
    import TransferEngine
    import VFS

    @testable import LocalFS

    /// The transfer engine on a real volume. The files are checked with direct system calls.
    @Suite(.tags(.localDisk, .local), DiskImageTrait([.apfs, .exFAT]))
    struct LocalDisk_Local_Quarantine {
        private static let name = "com.apple.quarantine"

        /// Copies a file into a new directory of the volume, and returns where it is.
        private func copy(
            from source: any FileSystem, _ path: VFSPath, to format: VolumeFormat, isOn: Bool = true
        ) async throws -> (file: VFSPath, details: ItemDetails) {
            let directory = try await LocalDisk_Local_Mutations.directory(format)
            let file = try directory.appending("file")
            let item = TransferItem(
                item: JobItem(
                    id: 1, jobID: UUID(), kind: .file, action: .copy,
                    source: Location(fileSystem: source.id, path: path),
                    destination: Location(fileSystem: .local, path: file), size: 0, bytesDone: 0, state: .running,
                    lastError: nil, conflict: nil, resultPath: nil, resultSnapshot: nil, wasServerSide: false,
                    verification: .notRun, warnings: [], previousAttributes: nil))
            let work = ItemWork(
                item: item, phase: .start,
                spec: JobSpec(
                    operation: .copy(sources: [], destinationDirectory: Location(fileSystem: .local, path: directory)),
                    preservePermissions: true),
                source: source, destination: LocalFS(), control: RunControl(speedLimit: nil), save: { _ in },
                quarantinesDownloads: isOn)
            return (file, try await DataPath().perform(work))
        }

        private func quarantine(of path: VFSPath) -> String? {
            var value = [UInt8](repeating: 0, count: 1024)
            let count = getxattr(DiskFileSystem.filePath(path), Self.name, &value, value.count, 0, XATTR_NOFOLLOW)
            return count < 0 ? nil : String(decoding: value.prefix(count), as: UTF8.self)
        }

        @Test(arguments: [VolumeFormat.apfs, .exFAT], [true, false])
        func aDownloadIsMarkedUnlessTheSettingIsOff(_ format: VolumeFormat, isOn: Bool) async throws {
            let remote = InMemoryFileSystem(id: .connection(UUID()))
            let source = try VFSPath.root.appending("file")
            try await remote.writeFile(source, Data("content".utf8), options: WriteOptions(mode: .create))
            let date = Timestamp(seconds: 1_000_000_000, nanoseconds: 0, precision: .second, zoneKnown: true)
            try await remote.setAttributes(source, AttributeChanges(modified: date, permissions: 0o444))

            let (file, details) = try await copy(from: remote, source, to: format, isOn: isOn)
            #expect(details.verification == .passed)
            let mark = quarantine(of: file)
            #expect((mark != nil) == isOn)
            if mark != nil {
                // The system keeps the name of the app beside the attribute.
                let values = try URL(filePath: DiskFileSystem.filePath(file))
                    .resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
                #expect(values?[kLSQuarantineAgentNameKey as String] as? String == "CleanerFiles")
                #expect(
                    values?[kLSQuarantineTypeKey as String] as? String == kLSQuarantineTypeOtherDownload as String)
            }
            // The mark comes before what ends the right to write, and does not change the date.
            let status = try itemStatus(file)
            #expect(status.st_mtimespec.tv_sec == 1_000_000_000)
            if format == .apfs { #expect(status.st_mode & 0o777 == 0o444) }
        }

        /// As the system does it for a copy in the Finder.
        @Test func aLocalFileIsNotMarkedAndKeepsItsLock() async throws {
            let source = try await LocalDisk_Local_Mutations.directory(.apfs).appending("source")
            try await DiskFileSystem().writeFile(source, Data("content".utf8))
            try #require(lchflags(DiskFileSystem.filePath(source), UInt32(UF_IMMUTABLE)) == 0)
            let (file, details) = try await copy(from: LocalFS(), source, to: .apfs)
            defer {
                for path in [source, file] { lchflags(DiskFileSystem.filePath(path), 0) }
            }
            #expect(details.warnings == [])
            #expect(quarantine(of: file) == nil)
            #expect(try itemStatus(file).st_flags & UInt32(UF_IMMUTABLE) != 0)
        }
    }
#endif
