import Dispatch
import Foundation
import VFS

/// By the device numbers, because a folder can be reached through a symbolic link. An item that is a link counts itself.
/// False also when one of them cannot be read.
package func areOnOneVolume(_ items: [VFSPath], _ folder: VFSPath) async -> Bool {
    await withCheckedContinuation { continuation in
        // A volume that does not answer must not block a thread of the concurrency pool.
        DispatchQueue.global(qos: .userInitiated).async {
            let device = deviceNumber(folder, followsLink: true)
            continuation.resume(
                returning: device != nil && items.allSatisfy { deviceNumber($0, followsLink: false) == device })
        }
    }
}

private func deviceNumber(_ path: VFSPath, followsLink: Bool) -> dev_t? {
    var status = stat()
    let result = withFilePath(path) { fstatat(AT_FDCWD, $0, &status, followsLink ? 0 : AT_SYMLINK_NOFOLLOW) }
    return result == 0 ? status.st_dev : nil
}
