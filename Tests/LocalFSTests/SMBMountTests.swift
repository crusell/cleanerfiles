#if canImport(Darwin)
    import Foundation
    import TestSupport
    import Testing
    import VFS

    @testable import LocalFS

    /// Mounts the shares of the service `samba` through NetFS, without a window. Each test ejects what it has mounted.
    @Suite(.tags(.local), .serialized, .requires(.smbMain), .timeLimit(.minutes(1)))
    struct Integration_Local_SMBMount {
        private let list = VolumeList(includesHidden: true)

        @Test func aShareIsMountedListedFoundAgainAndEjected() async throws {
            let system = try system()
            let connection = try connection()
            try await withMount(connection) { mountPoint in
                // At once: a lookup must not miss a new mount.
                #expect(system.mountedShares().contains { $0.path == mountPoint })
                #expect(try await NetworkShareMounter(system: system).mount(connection) == mountPoint)
                #expect(system.mountedShares().count { $0.address.path == "/cfmtest" } == 1)

                let volume = try await volume(at: mountPoint)
                #expect(!volume.isLocal)
                let fileSystem = LocalFS()
                let seed = try mountPoint.appending("seed")
                var names: Set<String> = []
                for try await entries in fileSystem.list(seed) { names.formUnion(entries.map(\.name.display)) }
                #expect(names.isSuperset(of: ["empty", "many", "names", "size-0", "size-8388608"]))
                var count = 0
                for try await entries in fileSystem.list(try seed.appending("many")) { count += entries.count }
                #expect(count == 5000)
            }
        }

        @Test func theVolumeListReportsTheShare() async throws {
            let updates = list.updates()
            let mounted = Recorder<ContinuousClock.Instant>()
            try await withMount(try connection()) { mountPoint in
                mounted.append(.now)
                for await volumes in updates where volumes.contains(where: { $0.path == mountPoint }) { break }
                #expect(ContinuousClock.now - mounted.values[0] < .seconds(1))
            }
            let ejected = ContinuousClock.now
            for await volumes in updates where volumes.allSatisfy({ $0.name != "cfmtest" }) { break }
            #expect(ContinuousClock.now - ejected < .seconds(1))
        }

        @Test func aShareWithASpaceInItsName() async throws {
            try await withMount(try connection("cfm share")) { mountPoint in
                let file = try mountPoint.appending("file-\(UUID().uuidString)")
                try await LocalFS().writeFile(file, Data("text".utf8))
                #expect(try await LocalFS().stat(file, followSymlinks: false).size == 4)
                try await LocalFS().remove(file)
            }
        }

        /// macOS tries the sign-ins that it has kept after the given one, so it can let a wrong password pass.
        @Test func aWrongPasswordIsRefused() async throws {
            let connection = try connection()
            let mounter = NetworkShareMounter(system: NetFSShareSystem(passwordForTests: "wrong"))
            do {
                try await eject(try await volume(at: try await mounter.mount(connection)))
            } catch VFSError.authenticationFailed {
                return
            }
            try Test.cancel("macOS has kept a sign-in to the test server; it goes when you log out")
        }

        /// macOS gives the same code as for a server that does not answer.
        @Test func aMissingShareLooksLikeATimeout() async throws {
            let mounter = NetworkShareMounter(system: try system())
            await #expect(throws: VFSError.timedOut) { _ = try await mounter.mount(try connection("missing")) }
        }

        @Test(arguments: ["WORKGROUP\\", "WORKGROUP;"])
        func theDomainOfTheUserIsAccepted(_ domain: String) async throws {
            var connection = try connection()
            connection.user = domain + (try #require(TestEndpoints.user))
            let mounter = NetworkShareMounter(system: try system())
            try await withMount(connection) { mountPoint in
                let again = try await mounter.mount(connection)
                #expect(again == mountPoint)
            }
        }

        /// The server tells macOS of it, and the look every 10 s comes besides. Only the look says `changed`.
        @Test func aChangeOnTheServerIsReported() async throws {
            let stack = try ComposeStack()
            try await withMount(try connection()) { mountPoint in
                let watcher = try await DirectoryWatcher(try mountPoint.appending("scratch"))
                #expect(watcher.polls)
                let start = ContinuousClock.now
                try await stack.exec("samba", ["touch", "/home/test/scratch/from-the-server"])
                var iterator = watcher.changes.makeAsyncIterator()
                #expect(await iterator.next() == .needsFullListing)
                #expect(ContinuousClock.now - start < .seconds(5))
                while let change = await iterator.next(), change != .changed {}
                #expect(ContinuousClock.now - start < .seconds(20))
                try await stack.exec("samba", ["rm", "/home/test/scratch/from-the-server"])
            }
        }

        @Test func aStoppedServerDoesNotHoldUpTheVolumeList() async throws {
            let stack = try ComposeStack()
            let result: Result<Void, any Error>
            do {
                try await withMount(try connection()) { _ in
                    try await DiskImage.withScratchDirectory { directory in
                        let image = try await DiskImage.create(.apfs, in: directory)
                        let updates = list.updates()
                        // Ends the container, and with it this command.
                        _ = try? await stack.exec("samba", ["kill", "1"])
                        let mountPoint = try DiskFileSystem.path(try await image.attach())
                        let start = ContinuousClock.now
                        for await volumes in updates where volumes.contains(where: { $0.path == mountPoint }) { break }
                        // Within 1 s on a quiet Mac, 2.3 s seen in a full run. A call that waits for the server blocks for
                        // more than 60 s.
                        #expect(ContinuousClock.now - start < .seconds(10))
                    }
                }
                result = .success(())
            } catch {
                result = .failure(error)
            }
            try await stack.restart("samba")
            // The next test needs it.
            try await stack.exec("samba", ["sh", "-c", "until nc -z 127.0.0.1 445; do sleep 0.1; done"])
            try result.get()
        }

        // MARK: Helpers

        private func system() throws -> NetFSShareSystem {
            let password: String = try #require(TestEndpoints.password)
            return NetFSShareSystem(passwordForTests: password)
        }

        private func connection(_ share: String = "cfmtest") throws -> ConnectionSpec {
            let endpoint = try #require(TestEndpoints.current.value(for: TestServer.smbMain.key)).split(separator: ":")
            var connection = ConnectionSpec(protocol: .smb, host: String(endpoint[0]))
            connection.port = UInt16(endpoint[1])
            connection.user = TestEndpoints.user
            var options = SMBOptions()
            options.share = share
            connection.options = .smb(options)
            return connection
        }

        private func volume(at mountPoint: VFSPath) async throws -> Volume {
            try #require(await list.volumes().first { $0.path == mountPoint })
        }

        /// Again while it is in use: macOS can look into a new volume for a moment.
        private func eject(_ volume: Volume) async throws {
            try await withDeadline(.seconds(30)) {
                while true {
                    do {
                        return try await list.eject(volume)
                    } catch VFSError.other(domain: "POSIX", code: Int(EBUSY), message: _) {
                        try await Task.sleep(for: .milliseconds(200))
                    }
                }
            }
        }

        private func withMount(
            _ connection: ConnectionSpec, _ body: (_ mountPoint: VFSPath) async throws -> Void
        ) async throws {
            let system = try system()
            let mountPoint = try await NetworkShareMounter(system: system).mount(connection)
            let result: Result<Void, any Error>
            do { result = .success(try await body(mountPoint)) } catch { result = .failure(error) }
            try await eject(try await volume(at: mountPoint))
            #expect(!system.mountedShares().contains { $0.path == mountPoint })
            try result.get()
        }
    }
#endif
