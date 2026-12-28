#if DEBUG
    import EngineProtocol
    import Foundation
    import InMemoryFS
    import VFS

    extension BackendRegistry {
        /// False when `spec` is an ordinary connection.
        func connectDebugConnection(_ spec: ConnectionSpec) async throws -> Bool {
            guard let setup = DebugConnection.setup(of: spec) else { return false }
            var capabilities = Capabilities.inMemoryDefault
            capabilities.readOnly = setup.isReadOnly
            // The engine forwards the batches of a backend as they are, so this is the size the app sees.
            let fileSystem = InMemoryFileSystem(
                id: .connection(spec.id), capabilities: capabilities, listBatchSize: 1_000)
            let writable = fileSystem.view(capabilities: .inMemoryDefault)
            for index in 0..<setup.fileCount {
                let path = try VFSPath.root.appending(DebugConnection.fileName(index))
                try await writable.openWrite(path, options: WriteOptions(mode: .create)).finish()
            }
            try await add(setup.tree, to: .root, of: writable)
            register(DebugFileSystem(fileSystem, batchDelay: .milliseconds(setup.batchDelayMilliseconds)))
            return true
        }

        private func add(
            _ nodes: [DebugConnection.Node], to directory: VFSPath, of fileSystem: InMemoryFileSystem
        ) async throws {
            for node in nodes {
                switch node {
                case .file(let name, let size):
                    let path = try directory.appending(name)
                    let sink = try await fileSystem.openWrite(path, options: WriteOptions(mode: .create))
                    try await sink.write(Data(count: size))
                    try await sink.finish()
                case .directory(let name, let children):
                    let path = try directory.appending(name)
                    try await fileSystem.createDirectory(path)
                    try await add(children, to: path, of: fileSystem)
                case .symlink(let name, let target):
                    try await fileSystem.createSymlink(at: directory.appending(name), target: target)
                case .deniedDirectory(let name):
                    let path = try directory.appending(name)
                    try await fileSystem.createDirectory(path)
                    await fileSystem.deny(path)
                }
            }
        }
    }
#endif
