#if canImport(Darwin)
    import Darwin
    import Dispatch
    import Synchronization
    import VFS

    /// Reads the facts of network volumes apart from each other and for a limited time, because a call on a share whose
    /// server has gone can block for minutes (seen for more than 60 s, macOS 27.2.1).
    final class NetworkVolumes: Sendable {
        private struct Key: Hashable {
            let path: VFSPath
            let id: [Int32]  // of the mount: a share can be mounted again in the same place

            init(_ path: VFSPath, _ mount: statfs) {
                self.path = path
                id = [mount.f_fsid.val.0, mount.f_fsid.val.1]
            }
        }

        private struct State {
            var reading: [Key: DispatchGroup] = [:]
            var known: [Key: Volume] = [:]
        }

        private let limit: DispatchTimeInterval
        private let read: @Sendable (VFSPath) -> Volume?
        private let queue = BlockingQueue()
        private let state = Mutex(State())

        /// `read` can block, and returns nil when the volume has vanished.
        init(limit: DispatchTimeInterval, read: @escaping @Sendable (VFSPath) -> Volume?) {
            self.limit = limit
            self.read = read
        }

        /// Blocks for no longer than the limit. A volume that has not answered by then has the facts of the last
        /// answer, or else those that the system keeps itself.
        func volumes(_ mounts: [statfs]) -> [VFSPath: Volume] {
            let reads = mounts.compactMap { mount in
                mountPoint(of: mount).map { path in (path, mount, startReading(Key(path, mount))) }
            }
            let deadline = DispatchTime.now() + limit
            var volumes: [VFSPath: Volume] = [:]
            for (path, mount, group) in reads {
                let hasAnswered = group.wait(timeout: deadline) == .success
                let known = state.withLock { $0.known[Key(path, mount)] }
                volumes[path] = known ?? (hasAnswered ? nil : Volume(path, mount))
            }
            return volumes
        }

        /// Joins a read that has not ended, so a share without an answer holds one thread only.
        private func startReading(_ key: Key) -> DispatchGroup {
            state.withLock { state in
                if let group = state.reading[key] { return group }
                let group = DispatchGroup()
                state.reading[key] = group
                group.enter()
                queue.submit { [self] in
                    let volume = read(key.path)
                    self.state.withLock {
                        $0.known[key] = volume
                        $0.reading[key] = nil
                    }
                    group.leave()
                }
                return group
            }
        }
    }

    extension Volume {
        /// From what the system keeps itself, so nothing here asks the server.
        fileprivate init(_ path: VFSPath, _ mount: statfs) {
            self.path = path
            name = path.components.last?.display ?? "/"
            isInternal = false
            isRemovable = false
            isEjectable = false
            isLocal = false
            isReadOnly = mount.f_flags & UInt32(MNT_RDONLY) != 0
            totalCapacity = mount.f_blocks.multipliedReportingOverflow(by: UInt64(mount.f_bsize)).partialValue
            availableCapacity = mount.f_bavail.multipliedReportingOverflow(by: UInt64(mount.f_bsize)).partialValue
            formatDescription = nil
            uuid = nil
            supportsCloning = false
            isCaseSensitive = false
        }
    }
#endif
