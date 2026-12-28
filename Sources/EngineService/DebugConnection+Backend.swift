#if DEBUG
    import EngineProtocol
    import InMemoryFS
    import VFS

    extension BackendRegistry {
        /// False when `spec` is an ordinary connection.
        func connectDebugConnection(_ spec: ConnectionSpec) async throws -> Bool {
            guard let fileCount = DebugConnection.fileCount(of: spec) else { return false }
            // The engine forwards the batches of a backend as they are, so this is the size the app sees.
            let fileSystem = InMemoryFileSystem(id: .connection(spec.id), listBatchSize: 1_000)
            for index in 0..<fileCount {
                let path = try VFSPath.root.appending(DebugConnection.fileName(index))
                try await fileSystem.openWrite(path, options: WriteOptions(mode: .create)).finish()
            }
            register(fileSystem)
            return true
        }
    }
#endif
