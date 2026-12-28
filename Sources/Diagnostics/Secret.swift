#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// Secret bytes. Its descriptions and its mirror show `<redacted>`, and the bytes are overwritten on release.
// @unchecked: the buffer is written only in init and deinit.
public final class Secret: @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    private let buffer: UnsafeMutableRawBufferPointer
    private let onErase: (@Sendable (UnsafeRawBufferPointer) -> Void)?

    public convenience init(bytes: some Collection<UInt8>) {
        self.init(bytes: bytes, onErase: nil)
    }

    /// `onErase` is a test hook: it sees the buffer after it was overwritten and before it is freed.
    package init(bytes: some Collection<UInt8>, onErase: (@Sendable (UnsafeRawBufferPointer) -> Void)?) {
        buffer = .allocate(byteCount: bytes.count, alignment: 1)
        buffer.copyBytes(from: bytes)
        self.onErase = onErase
    }

    deinit {
        // A plain store to memory that is freed next may be removed by the optimiser.
        if let base = buffer.baseAddress, !buffer.isEmpty {
            #if canImport(Darwin)
                _ = memset_s(base, buffer.count, 0, buffer.count)
            #else
                explicit_bzero(base, buffer.count)
            #endif
        }
        onErase?(UnsafeRawBufferPointer(buffer))
        buffer.deallocate()
    }

    public func withUnsafeBytes<Result>(_ body: (UnsafeRawBufferPointer) throws -> Result) rethrows -> Result {
        // Without this the release, and with it the overwrite, could come before `body` has returned.
        try withExtendedLifetime(self) { try body(UnsafeRawBufferPointer(buffer)) }
    }

    public var description: String { "<redacted>" }
    public var debugDescription: String { "<redacted>" }
    public var customMirror: Mirror { Mirror(self, unlabeledChildren: ["<redacted>"]) }
}
