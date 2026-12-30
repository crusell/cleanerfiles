import VFS

/// Copies everything with one chunk in flight: the next read waits until the write has returned. Calls
/// `control.willWrite` before each write and `control.didWrite` after it. Returns the number of bytes read.
/// Neither closes the source nor ends the sink.
///
/// `sinkHasOwnLimits`: a write returns only when a whole part is sent, which the sink limits in time itself, so the
/// stall watchdog does not watch it. Reading the source is watched. `afterWrite` runs before the next chunk is written.
package func copyBytes(
    from source: any ByteSource, to sink: any ByteSink, chunkSize: Int, control: RunControl,
    sinkHasOwnLimits: Bool = false, afterWrite: () async throws -> Void = {}
) async throws -> UInt64 {
    var total: UInt64 = 0
    while let chunk = try await source.read(upTo: chunkSize) {
        try await control.willWrite(chunk.count)
        if sinkHasOwnLimits { control.isSending = true }
        defer { if sinkHasOwnLimits { control.isSending = false } }
        try await sink.write(chunk)
        total += UInt64(chunk.count)
        control.didWrite(chunk.count)
        try await afterWrite()
    }
    return total
}
