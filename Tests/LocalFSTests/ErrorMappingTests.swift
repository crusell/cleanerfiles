import Foundation
import Testing
import VFS

@testable import LocalFS

@Suite(.tags(.unit, .local))
struct Unit_Local_ErrorMapping {
    private static let path = try! VFSPath.root.appending("folder").appending("name")

    /// The list of local-files.md section 5.1, and three more that the conformance suite wants typed.
    @Test(arguments: [
        (ENOENT, VFSError.notFound(path)), (EEXIST, .alreadyExists(path)), (EACCES, .permissionDenied(path)),
        (EPERM, .permissionDenied(path)), (ENOSPC, .insufficientSpace), (EDQUOT, .quotaExceeded), (EROFS, .readOnly),
        (ENAMETOOLONG, .nameInvalid("name")), (EILSEQ, .nameInvalid("name")), (ENOTEMPTY, .directoryNotEmpty(path)),
        (ENOTDIR, .notADirectory(path)), (EISDIR, .isADirectory(path)), (ELOOP, .notFound(path)),
    ])
    func aListedCode(_ code: Int32, _ expected: VFSError) {
        #expect(posixError(code, Self.path) == expected)
    }

    @Test func anyOtherCode() {
        #expect(
            posixError(EIO, Self.path) == .other(domain: "POSIX", code: Int(EIO), message: "Input/output error"))
    }

    /// What exFAT answers for a name that is not valid UTF-8.
    @Test func anInvalidArgument() throws {
        let invalid = try VFSPath.root.appending(FileName(raw: Data([0x61, 0xFF])))
        #expect(posixError(EINVAL, invalid) == .nameInvalid("a\u{FFFD}"))
        let other = VFSError.other(domain: "POSIX", code: Int(EINVAL), message: "Invalid argument")
        #expect(posixError(EINVAL, Self.path) == other)
        #expect(posixError(EINVAL, .root) == other)
        #expect(try posixError(EINVAL, invalid.appending("name")) == other, "Only the last component counts")
    }
}
