#if canImport(Darwin)
    import DiskArbitration
    import Dispatch
    import Foundation
    import VFS

    /// The facts of one mounted volume.
    public struct Volume: Sendable, Equatable, Identifiable {
        public let path: VFSPath  // the mount point
        public let name: String
        public let isInternal, isRemovable, isEjectable, isLocal, isReadOnly: Bool
        public let totalCapacity, availableCapacity: UInt64?
        public let formatDescription: String?
        public let uuid: UUID?
        public let supportsCloning, isCaseSensitive: Bool

        public var id: VFSPath { path }
    }

    /// The mounted volumes, without the hidden ones (`local-files.md` section 12).
    public struct VolumeList: Sendable {
        private let includesHidden: Bool
        private let onTeardown: (@Sendable () -> Void)?
        private let queue = BlockingQueue()

        public init() {
            self.init(includesHidden: false)
        }

        /// For tests, whose images are hidden: `onTeardown` is called when nothing holds the context of the
        /// notifications any more.
        init(includesHidden: Bool, onTeardown: (@Sendable () -> Void)? = nil) {
            self.includesHidden = includesHidden
            self.onTeardown = onTeardown
        }

        public func volumes() async -> [Volume] {
            await withCheckedContinuation { continuation in
                queue.submit { [includesHidden] in
                    continuation.resume(returning: mountedVolumes(includesHidden: includesHidden))
                }
            }
        }

        /// The current list, then the list after each mount, unmount or rename, for one consumer. While the consumer is
        /// busy, only the newest list waits. Ends without a list when the system gives no DiskArbitration session.
        public func updates() -> AsyncStream<[Volume]> {
            let (updates, continuation) = AsyncStream.makeStream(
                of: [Volume].self, bufferingPolicy: .bufferingNewest(1))
            let source = VolumeSource(continuation, includesHidden: includesHidden, onTeardown: onTeardown)
            // Before the start, which can finish the stream.
            continuation.onTermination = { _ in source.stop() }
            source.start()
            return updates
        }

        /// Unmounts all volumes of the disk and ejects it, without force and without a dialog of the system.
        ///
        /// A volume in use throws `VFSError.other` with the domain "POSIX" and the code `EBUSY`. The app recognises
        /// "in use" by these two values.
        public func eject(_ volume: Volume) async throws {
            guard let url = fileURL(volume.path) else { throw VFSError.notFound(volume.path) }
            do {
                try await FileManager.default.unmountVolume(at: url, options: [.allPartitionsAndEjectDisk, .withoutUI])
            } catch CocoaError.fileManagerUnmountBusy {
                throw posixError(EBUSY, volume.path)
            } catch {
                throw vfsError(error as NSError, volume.path, "eject")
            }
        }
    }

    /// For all lists, so that a share without an answer holds one thread only.
    private let networkVolumes = NetworkVolumes(limit: .milliseconds(300)) { fileURL($0).flatMap(Volume.init) }

    /// Blocks. The URLs are new in each call, so no value comes from the cache of a URL.
    private func mountedVolumes(includesHidden: Bool) -> [Volume] {
        let mounts = mountedFileSystems().filter { includesHidden || $0.f_flags & UInt32(MNT_DONTBROWSE) == 0 }
        let shares = networkVolumes.volumes(mounts.filter { $0.f_flags & UInt32(MNT_LOCAL) == 0 })
        return mounts.compactMap { mount in
            guard let path = mountPoint(of: mount) else { return nil }
            guard mount.f_flags & UInt32(MNT_LOCAL) != 0 else { return shares[path] }
            return fileURL(path).flatMap(Volume.init)
        }
    }

    /// Not `FileManager.mountedVolumeURLs`, which can lack a volume for 8 to 17 ms after it was mounted (macOS 27.2.1).
    func mountedFileSystems() -> [statfs] {
        var volumes: [statfs] = []
        var count = 0
        repeat {
            // With room for volumes that are mounted between the two calls.
            volumes = Array(repeating: .init(), count: Int(max(0, getfsstat(nil, 0, MNT_NOWAIT))) + 16)
            count = Int(getfsstat(&volumes, Int32(volumes.count * MemoryLayout<statfs>.stride), MNT_NOWAIT))
        } while count == volumes.count
        return Array(volumes.prefix(max(0, count)))
    }

    func mountPoint(of volume: statfs) -> VFSPath? {
        withUnsafeBytes(of: volume.f_mntonname) { try? vfsPath($0.prefix { $0 != 0 }) }
    }

    extension Volume {
        /// nil when the volume has vanished.
        fileprivate init?(_ url: URL) {
            let keys: Set<URLResourceKey> = [
                .volumeLocalizedNameKey, .volumeIsInternalKey, .volumeIsRemovableKey,
                .volumeIsEjectableKey, .volumeIsLocalKey, .volumeIsReadOnlyKey, .volumeTotalCapacityKey,
                .volumeAvailableCapacityKey, .volumeLocalizedFormatDescriptionKey, .volumeUUIDStringKey,
                .volumeSupportsFileCloningKey, .volumeSupportsCaseSensitiveNamesKey,
            ]
            // The folder of a mount point can outlive the volume, and then has the facts of the volume below it.
            guard let path = try? vfsPath(url), isMountPoint(path),
                let values = try? url.resourceValues(forKeys: keys)
            else { return nil }
            self.path = path
            name = values.volumeLocalizedName ?? url.lastPathComponent
            // A disk image, for one, has no value for "internal".
            isInternal = values.volumeIsInternal ?? false
            isRemovable = values.volumeIsRemovable ?? false
            isEjectable = values.volumeIsEjectable ?? false
            isLocal = values.volumeIsLocal ?? false
            isReadOnly = values.volumeIsReadOnly ?? false
            totalCapacity = values.volumeTotalCapacity.flatMap(UInt64.init(exactly:))
            availableCapacity = values.volumeAvailableCapacity.flatMap(UInt64.init(exactly:))
            formatDescription = values.volumeLocalizedFormatDescription
            uuid = values.volumeUUIDString.flatMap(UUID.init(uuidString:))
            supportsCloning = values.volumeSupportsFileCloning ?? false
            isCaseSensitive = values.volumeSupportsCaseSensitiveNames ?? false
        }
    }

    /// Not `isVolumeKey`, which is false for a moment now and then while other volumes come and go (macOS 27.2).
    private func isMountPoint(_ path: VFSPath) -> Bool {
        var volume = statfs()
        guard withFilePath(path, { statfs($0, &volume) }) == 0 else { return false }
        return mountPoint(of: volume) == path
    }

    /// The context of the DiskArbitration callbacks. NSWorkspace has the same notifications, but it is AppKit, which the
    /// engine does not load.
    // @unchecked is safe because the mutable state is used only on the serial queue.
    private final class VolumeSource: @unchecked Sendable {
        private let queue = DispatchQueue(label: "org.crusell.cleanerfiles.localfs.volumes")
        private let readingQueue = BlockingQueue()
        private let continuation: AsyncStream<[Volume]>.Continuation
        private let includesHidden: Bool
        private let onTeardown: (@Sendable () -> Void)?

        private var session: DASession?
        private var last: [Volume]?
        private var isReadScheduled = false
        private var isReading = false
        private var isStale = false

        // Kept, because a callback is unregistered by its address.
        private static let appeared: DADiskAppearedCallback = { _, context in VolumeSource.changed(context) }
        private static let disappeared: DADiskDisappearedCallback = { _, context in VolumeSource.changed(context) }
        private static let descriptionChanged: DADiskDescriptionChangedCallback = { _, _, context in
            VolumeSource.changed(context)
        }

        init(
            _ continuation: AsyncStream<[Volume]>.Continuation, includesHidden: Bool,
            onTeardown: (@Sendable () -> Void)?
        ) {
            self.continuation = continuation
            self.includesHidden = includesHidden
            self.onTeardown = onTeardown
        }

        deinit { onTeardown?() }

        func start() {
            queue.async { [self] in
                guard let session = DASessionCreate(nil) else {
                    continuation.finish()
                    return
                }
                self.session = session
                // Released in `stop`.
                let context = Unmanaged.passRetained(self).toOpaque()
                DASessionSetDispatchQueue(session, queue)
                DARegisterDiskAppearedCallback(session, nil, Self.appeared, context)
                DARegisterDiskDisappearedCallback(session, nil, Self.disappeared, context)
                let keys = [kDADiskDescriptionVolumePathKey, kDADiskDescriptionVolumeNameKey] as CFArray
                DARegisterDiskDescriptionChangedCallback(session, nil, keys, Self.descriptionChanged, context)
                // After the registration, so that no mount falls between.
                read()
            }
        }

        /// Can be called more than once and on any thread.
        func stop() {
            queue.async { [self] in
                guard let session else { return }
                self.session = nil
                // On the queue of the session, so no callback runs now, and none comes after this.
                let context = Unmanaged.passUnretained(self)
                for callback in [
                    unsafeBitCast(Self.appeared, to: UnsafeMutableRawPointer.self),
                    unsafeBitCast(Self.disappeared, to: UnsafeMutableRawPointer.self),
                    unsafeBitCast(Self.descriptionChanged, to: UnsafeMutableRawPointer.self),
                ] {
                    DAUnregisterCallback(session, callback, context.toOpaque())
                }
                DASessionSetDispatchQueue(session, nil)
                context.release()
            }
        }

        private static func changed(_ context: UnsafeMutableRawPointer?) {
            Unmanaged<VolumeSource>.fromOpaque(context!).takeUnretainedValue().scheduleRead()
        }

        /// One mount makes several callbacks, and the registration makes one for each disk.
        private func scheduleRead() {
            guard !isReadScheduled else { return }
            isReadScheduled = true
            queue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
                self?.isReadScheduled = false
                self?.read()
            }
        }

        private func read() {
            guard session != nil else { return }
            guard !isReading else {
                isStale = true
                return
            }
            isReading = true
            readingQueue.submit { [weak self, queue, includesHidden] in
                let volumes = mountedVolumes(includesHidden: includesHidden)
                queue.async { [weak self] in self?.finishReading(volumes) }
            }
        }

        private func finishReading(_ volumes: [Volume]) {
            isReading = false
            guard session != nil else { return }
            if volumes != last {
                last = volumes
                continuation.yield(volumes)
            }
            if isStale {
                isStale = false
                read()
            }
        }
    }
#endif
