import Foundation
import VFS

extension FileSystem {
    /// Removes a file, a symlink or a directory with its content.
    package func removeTree(_ path: VFSPath) async throws {
        if try await stat(path, followSymlinks: false).kind == .directory {
            // The listing is read to its end first, because a session with one channel cannot remove during a listing.
            var entries: [Entry] = []
            for try await batch in list(path) {
                entries += batch
            }
            for entry in entries {
                try await removeTree(path.appending(entry.name))
            }
        }
        try await remove(path)
    }

    package func readAll(_ path: VFSPath) async throws -> Data {
        let source = try await openRead(path, offset: 0)
        var result = Data()
        do {
            while let chunk = try await source.read(upTo: 1 << 20) {
                result.append(chunk)
            }
        } catch {
            await source.close()
            throw error
        }
        await source.close()
        return result
    }

    package func writeFile(_ path: VFSPath, _ data: Data, options: WriteOptions = WriteOptions(mode: .create))
        async throws
    {
        let sink = try await openWrite(path, options: options)
        do {
            if !data.isEmpty {
                try await sink.write(data)
            }
            try await sink.finish()
        } catch {
            await sink.abort()
            throw error
        }
    }
}
