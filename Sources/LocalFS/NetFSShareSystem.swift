#if canImport(Darwin)
    import Darwin
    import Dispatch
    import Foundation
    import NetFS
    import VFS

    /// The only code that calls NetFS (ADR 0020).
    struct NetFSShareSystem: ShareSystem {
        /// Only for tests: signs in with this password, and macOS shows no window.
        var passwordForTests: String?

        func mountedShares() -> [(path: VFSPath, address: URL)] {
            // Not `FileManager.mountedVolumeURLs`, which can lack a new volume for some milliseconds after the mount.
            var list: UnsafeMutablePointer<statfs>?
            let count = getmntinfo_r_np(&list, MNT_NOWAIT)
            defer { free(list) }
            return UnsafeBufferPointer(start: list, count: Int(max(count, 0))).compactMap { volume in
                // A share that another user has mounted cannot be opened by this one.
                guard volume.f_flags & UInt32(MNT_LOCAL) == 0, volume.f_owner == getuid(),
                    let path = withUnsafeBytes(of: volume.f_mntonname, { try? vfsPath($0.prefix { $0 != 0 }) }),
                    let url = fileURL(path),
                    let address = try? url.resourceValues(forKeys: [.volumeURLForRemountingKey]).volumeURLForRemounting
                else { return nil }
                return (path, address)
            }
        }

        func mount(
            _ address: URL, user: String?, on queue: DispatchQueue,
            completion: @escaping @Sendable (Int32, [String]) -> Void
        ) -> (status: Int32, cancel: @Sendable () -> Void) {
            let options = NSMutableDictionary()
            if passwordForTests != nil { options[kNAUIOptionKey] = kNAUIOptionNoUI }
            var request: AsyncRequestID?
            let status = NetFSMountURLAsync(
                address as CFURL, nil, user as CFString?, passwordForTests as CFString?, options, nil, &request, queue
            ) { status, _, mountPoints in
                completion(status, mountPoints as? [String] ?? [])
            }
            let id = RequestID(value: request)
            return (status, { NetFSMountURLCancel(id.value) })
        }
    }

    /// An opaque number of NetFS, which is only handed back.
    private struct RequestID: @unchecked Sendable {
        let value: AsyncRequestID?
    }
#endif
