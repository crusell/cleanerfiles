import Foundation
import VFS

extension FileSystem {
    /// Removes a file, a symlink or a directory with its content.
    package func removeTree(_ path: VFSPath) async throws {
        if try await stat(path, followSymlinks: false).kind == .directory {
            // The listing is read to its end first, because a session with one channel cannot remove during a listing.
            for entry in try await entries(path) {
                try await removeTree(path.appending(entry.name))
            }
        }
        try await remove(path)
    }

    /// The whole listing, read to its end.
    package func entries(_ directory: VFSPath) async throws -> [Entry] {
        var result: [Entry] = []
        for try await batch in list(directory) {
            result += batch
        }
        return result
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

    /// The size of `data` goes with the options when they give none, as the transfer engine gives that of its source:
    /// legacy SCP cannot upload without it.
    package func writeFile(_ path: VFSPath, _ data: Data, options: WriteOptions = WriteOptions(mode: .create))
        async throws
    {
        var options = options
        if options.expectedSize == nil { options.expectedSize = UInt64(data.count) }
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
