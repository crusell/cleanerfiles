import Foundation
import VFS

extension VFSError {
    static func posix(_ code: Int32) -> VFSError {
        .other(domain: "POSIX", code: Int(code), message: String(cString: strerror(code)))
    }
}
