import VFS

/// Copies everything with one chunk in flight: the next read waits until the write has returned. Calls
/// `control.willWrite` before each write and adds to `control.bytesDone` after it. Returns the number of bytes read.
/// Neither closes the source nor ends the sink.
package func copyBytes(from source: any ByteSource, to sink: any ByteSink, chunkSize: Int, control: RunControl)
    async throws -> UInt64
{
    var total: UInt64 = 0
    while let chunk = try await source.read(upTo: chunkSize) {
        try await control.willWrite(chunk.count)
        try await sink.write(chunk)
        total += UInt64(chunk.count)
        control.bytesDone += UInt64(chunk.count)
    }
    return total
}
