#if canImport(Darwin)
    import Darwin
    import Dispatch
    import TestSupport
    import Testing
    import VFS

    @testable import LocalFS

    @Suite(.tags(.unit, .local), .timeLimit(.minutes(1)))
    struct Unit_Local_NetworkVolumes {
        private let reads = Recorder<VFSPath>()
        private let answer = DispatchSemaphore(value: 0)

        @Test func aShareWithoutAnAnswerHoldsUpNoOther() throws {
            let (dead, good) = (try DiskFileSystem.path("/Volumes/dead"), try DiskFileSystem.path("/Volumes/good"))
            // Long enough for the other share to answer on a busy Mac.
            let volumes = volumes(blocking: dead, limit: .seconds(5))
            let found = volumes.volumes([mount(dead), mount(good)])
            #expect(found[good]?.name == "answered")
            let listed = try #require(found[dead])
            #expect(listed.name == "dead" && !listed.isLocal && listed.totalCapacity == 4096)
            answer.signal()
        }

        @Test func aShareWithoutAnAnswerIsAskedOnce() async throws {
            let dead = try DiskFileSystem.path("/Volumes/dead")
            let volumes = volumes(blocking: dead)
            #expect(volumes.volumes([mount(dead)])[dead]?.name == "dead")
            // The read can start late on a busy Mac.
            try await waitUntil { !reads.values.isEmpty }
            for _ in 1...2 { #expect(volumes.volumes([mount(dead)])[dead]?.name == "dead") }
            #expect(reads.values == [dead])
            // Then the late answer counts.
            answer.signal()
            answer.signal()
            try await waitUntil { volumes.volumes([mount(dead)])[dead]?.name == "answered" }
        }

        /// It is still mounted, so the panes that show it must not go to another folder.
        @Test func aShareThatFailsStaysListed() throws {
            let share = try DiskFileSystem.path("/Volumes/share")
            let volumes = NetworkVolumes(limit: .seconds(30), read: { _ in nil })
            #expect(volumes.volumes([mount(share)])[share]?.name == "share")
        }

        @Test func theLastAnswerIsKept() throws {
            let share = try DiskFileSystem.path("/Volumes/share")
            let volumes = volumes(blocking: share)
            answer.signal()
            while volumes.volumes([mount(share)])[share]?.name != "answered" {}
            #expect(volumes.volumes([mount(share)])[share]?.name == "answered")
            // Another mount in the same place.
            #expect(volumes.volumes([mount(share, id: 2)])[share]?.name == "share")
            answer.signal()
            answer.signal()
        }

        private func volumes(blocking blocked: VFSPath, limit: DispatchTimeInterval = .milliseconds(200))
            -> NetworkVolumes
        {
            NetworkVolumes(limit: limit) { [reads, answer] path in
                reads.append(path)
                if path == blocked { answer.wait() }
                return Volume(
                    path: path, name: "answered", isInternal: false, isRemovable: false, isEjectable: false,
                    isLocal: false, isReadOnly: false, totalCapacity: nil, availableCapacity: nil,
                    formatDescription: nil, uuid: nil, supportsCloning: false, isCaseSensitive: false)
            }
        }

        private func mount(_ path: VFSPath, id: Int32 = 1) -> statfs {
            var mount = statfs()
            mount.f_fsid.val = (id, 0)
            mount.f_bsize = 4096
            mount.f_blocks = 1
            withUnsafeMutableBytes(of: &mount.f_mntonname) { $0.copyBytes(from: DiskFileSystem.filePath(path).utf8) }
            return mount
        }
    }
#endif
