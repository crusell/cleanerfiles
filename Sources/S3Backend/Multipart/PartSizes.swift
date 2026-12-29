import VFS

/// Tests make them smaller.
struct PartSizes {
    /// Of an upload. This much also goes into one PutObject.
    var part = 16 << 20
    /// The most that one CopyObject takes.
    var oneCopy: UInt64 = 5 << 30
    /// Of a copy that needs more than one request, unless that makes too many.
    var copyPart: UInt64 = 512 << 20

    /// A part is in memory as a whole.
    static let largestPart = 64 << 20
    /// The limit of Amazon.
    static let mostParts = 10_000

    static let tooLarge = VFSError.unsupported(operation: "object larger than 625 GiB")
    /// The size was not known, or was larger than expected.
    static let tooManyParts = VFSError.unsupported(operation: "upload in more than 10,000 parts")

    func copyPart(for size: UInt64) -> UInt64 { max(copyPart, size.dividedRoundingUp(by: UInt64(Self.mostParts))) }

    func part(for expectedSize: UInt64?) throws -> Int {
        let needed = expectedSize.map { $0.dividedRoundingUp(by: UInt64(Self.mostParts)) } ?? 0
        guard needed <= UInt64(Self.largestPart) else { throw Self.tooLarge }
        return needed <= UInt64(part) ? part : Int(needed.dividedRoundingUp(by: 1 << 20)) << 20
    }
}

extension UInt64 {
    fileprivate func dividedRoundingUp(by divisor: UInt64) -> UInt64 { self / divisor + (self % divisor == 0 ? 0 : 1) }
}
