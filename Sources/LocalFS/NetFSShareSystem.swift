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
            let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil) ?? []
            return urls.compactMap { url in
                // A share that another user has mounted cannot be opened by this one.
                guard let path = try? vfsPath(url), owner(of: path) == getuid(),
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

    private func owner(of mountPoint: VFSPath) -> uid_t? {
        var volume = statfs()
        return withFilePath(mountPoint) { statfs($0, &volume) } == 0 ? volume.f_owner : nil
    }

    /// An opaque number of NetFS, which is only handed back.
    private struct RequestID: @unchecked Sendable {
        let value: AsyncRequestID?
    }
#endif
