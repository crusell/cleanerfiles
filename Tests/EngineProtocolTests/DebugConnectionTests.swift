// Only debug builds have DebugConnection, and the Perf tier builds all tests in release (testing.md section 18).
#if DEBUG
    import EngineProtocol
    import Testing
    import VFS

    struct Unit_Engine_DebugConnection {
        @Test(arguments: [0, 1, 2_500, 1_000_000])
        func specCarriesTheFileCount(fileCount: Int) {
            let id = ConnectionID()
            let spec = DebugConnection.spec(id: id, fileCount: fileCount)
            #expect(spec.id == id)
            #expect(DebugConnection.fileCount(of: spec) == fileCount)
        }

        @Test func anOrdinarySpecIsNoDebugConnection() {
            var spec = ConnectionSpec(protocol: .sftp, host: "example.com")
            spec.user = "3"
            #expect(DebugConnection.fileCount(of: spec) == nil)
        }

        @Test(arguments: ["-1", "1000001", "many", nil])
        func aCountThatIsMissingOrOutOfRangeIsRefused(user: String?) {
            var spec = DebugConnection.spec(fileCount: 1)
            spec.user = user
            #expect(DebugConnection.fileCount(of: spec) == nil)
        }

        @Test func fileNamesSortByIndex() {
            #expect(DebugConnection.fileName(0) == "file-000000")
            #expect(DebugConnection.fileName(999_999) == "file-999999")
        }
    }
#endif
