#if canImport(Darwin)
    import Darwin
    import Foundation
    import Synchronization
    import TestSupport
    import Testing
    import VFS

    @testable import LocalFS

    @Suite(.tags(.unit, .local), .timeLimit(.minutes(1)))
    struct Unit_Local_ShareMounter {
        private let system = ShareSystemDouble()

        private func mount(_ connection: ConnectionSpec) async throws -> VFSPath {
            try await NetworkShareMounter(system: system).mount(connection)
        }

        // MARK: the address

        @Test(
            arguments: [
                ("nas.local", nil, "cfmtest", "smb://nas.local/cfmtest"),
                ("127.0.0.1", 4450, "cfm share", "smb://127.0.0.1:4450/cfm%20share"),
                ("::1", 445, "100% ?#;@:é", "smb://[::1]:445/100%25%20%3F%23%3B%40%3A%C3%A9"),
                ("fd00::1", nil, "", "smb://[fd00::1]/"),
            ] as [(String, UInt16?, String, String)])
        func theAddressHasNoUser(_ host: String, _ port: UInt16?, _ share: String, _ address: String) async throws {
            system.answer = .completes(0, ["/Volumes/x"])
            _ = try await mount(smb(host, port: port, share: share, user: "DOMAIN\\someone"))
            #expect(system.mounts.values == [.init(address: address, user: "DOMAIN\\someone", isOnMainThread: false)])
        }

        @Test func theDomainIsPassedWithABackslash() async throws {
            system.answer = .completes(0, ["/Volumes/x"])
            _ = try await mount(smb("nas.local", user: "DOMAIN;someone"))
            #expect(system.mounts.values.map(\.user) == ["DOMAIN\\someone"])
        }

        @Test func theFirstMountPointIsReturned() async throws {
            system.answer = .completes(0, ["/Volumes/cfm share", "/Volumes/other"])
            #expect(try await mount(smb("nas")) == VFSPath.root.appending("Volumes").appending("cfm share"))
        }

        @Test func aConnectionThatIsNotSMBOrNotValidIsRefused() async throws {
            await #expect(throws: VFSError.unsupported(operation: "mount")) {
                try await mount(ConnectionSpec(protocol: .sftp, host: "nas"))
            }
            await #expect(throws: VFSError.nameInvalid("share")) { try await mount(smb("nas", share: "a/b")) }
            #expect(system.mounts.values.isEmpty)
        }

        // MARK: shares that are mounted already

        @Test(arguments: [
            ("smb://someone@NAS.local/CFMTest", true),
            ("smb://someone@nas.local:445/cfmtest", true),
            ("smb://nas.local/cfmtest", true),
            ("SMB://nas.local/cfmtest/", true),
            ("smb://nas.local:4450/cfmtest", false),
            ("smb://nas/cfmtest", false),
            ("smb://nas.local/cfmtest2", false),
            ("smb://nas.local/", false),
            ("smb://nas.local/cfmtest/folder", false),
            ("afp://nas.local/cfmtest", false),
        ])
        func aMountedShareIsMatched(_ address: String, _ isMatch: Bool) async throws {
            system.shares = [(try path("mounted"), try #require(URL(string: address)))]
            system.answer = .completes(0, ["/Volumes/new"])
            #expect(try await mount(smb("nas.local")) == path(isMatch ? "mounted" : "new"))
            #expect(system.mounts.values.isEmpty == isMatch)
        }

        @Test func aMountedShareIsMatchedByPortUserAndEncodedName() async throws {
            system.shares = [
                (try path("anna"), try #require(URL(string: "smb://anna@[::1]:4450/cfm%20share"))),
                (try path("bo"), try #require(URL(string: "smb://bo@[::1]:4450/cfm%20share"))),
            ]
            system.answer = .completes(0, ["/Volumes/new"])
            #expect(try await mount(smb("::1", port: 4450, share: "cfm share", user: "bo")) == path("bo"))
            #expect(try await mount(smb("::1", port: 4450, share: "cfm share")) == path("anna"))
            #expect(try await mount(smb("::1", port: 4450, share: "cfm share", user: "Bo")) == path("bo"))
            #expect(try await mount(smb("::1", port: 4450, share: "cfm share", user: "cy")) == path("new"))
        }

        /// For the state of a saved connection: nothing is mounted, and nothing is shown.
        @Test func aMountedShareIsFoundWithoutMounting() async throws {
            system.shares = [(try path("mounted"), try #require(URL(string: "smb://me@nas/cfmtest")))]
            let (me, you) = (smb("nas", user: "me"), smb("nas", user: "you"))
            let found = await NetworkShareMounter(system: system).mountPoints(
                of: [me, you, smb("nas", share: ""), ConnectionSpec(protocol: .sftp, host: "nas")])
            #expect(found == [me.id: try path("mounted")])
            #expect(system.mounts.values.isEmpty)
        }

        @Test func theDomainOfAUserIsWrittenInTwoWays() async throws {
            system.shares = [(try path("mounted"), try #require(URL(string: "smb://DOMAIN;me@nas/cfmtest")))]
            system.answer = .completes(0, ["/Volumes/new"])
            #expect(try await mount(smb("nas", user: "domain\\me")) == path("mounted"))
            #expect(try await mount(smb("nas", user: "me")) == path("new"))
        }

        /// The user picks the share in a window of macOS, so nothing can be compared before that.
        @Test func withoutAShareNameNothingIsLookedUp() async throws {
            system.shares = [(try path("mounted"), try #require(URL(string: "smb://nas/")))]
            system.answer = .completes(0, ["/Volumes/picked"])
            #expect(try await mount(smb("nas", share: "")) == path("picked"))
        }

        @Test func aShareThatIsMountedMeanwhileIsFound() async throws {
            let address = try #require(URL(string: "smb://nas/cfmtest"))
            let mounted = try path("mounted")
            system.onMount = { $0.shares = [(mounted, address)] }
            system.answer = .completes(EEXIST, [])
            #expect(try await mount(smb("nas")) == mounted)
        }

        @Test func theMountPointOfAnExistingMountIsUsed() async throws {
            system.answer = .completes(EEXIST, ["/Volumes/picked"])
            #expect(try await mount(smb("nas", share: "")) == path("picked"))
        }

        // MARK: errors

        private static let share = try! VFSPath.root.appending("cfmtest")

        private static let errors: [(Int32, VFSError)] = [
            (-128, .cancelled),
            (EACCES, .permissionDenied(share)), (EPERM, .permissionDenied(share)),
            (ENOENT, .notFound(share)), (-5998, .notFound(share)), (-6003, .notFound(share)),
            (ECONNREFUSED, .connectionRefused), (ETIMEDOUT, .timedOut),
            (-5996, .unsupported(operation: "mount")), (EEXIST, .alreadyExists(share)),
            (-6600, .other(domain: "NetFS", code: -6600, message: "macOS could not mount the share.")),
            (0, .other(domain: "NetFS", code: 0, message: "macOS could not mount the share.")),  // no mount point
        ]

        @Test(arguments: errors)
        func aStatusBecomesAnError(_ status: Int32, _ error: VFSError) async {
            system.answer = .completes(status, [])
            await #expect(throws: error) { try await mount(smb("nas")) }
        }

        @Test(arguments: [EAUTH, -5045, -5046, -5999, -5997, -6004])
        func aRefusedSignInIsAuthenticationFailed(_ status: Int32) async {
            system.answer = .completes(status, [])
            await expect { if case .authenticationFailed = $0 { true } else { false } }
        }

        @Test(arguments: [EHOSTUNREACH, EHOSTDOWN, ENETUNREACH])
        func aNetworkErrorKeepsItsCode(_ status: Int32) async {
            system.answer = .completes(status, [])
            await expect { if case .other("network", Int(status), _) = $0 { true } else { false } }
        }

        @Test func aMountThatDoesNotStartFails() async {
            system.answer = .fails(ETIMEDOUT)
            await #expect(throws: VFSError.timedOut) { try await mount(smb("nas")) }
        }

        private func expect(_ isExpected: (VFSError) -> Bool) async {
            do {
                _ = try await mount(smb("nas"))
                Issue.record("There was no error")
            } catch {
                #expect((error as? VFSError).map(isExpected) == true, "\(error)")
            }
        }

        // MARK: cancelling

        @Test func cancellingEndsTheWaitAndTheRequest() async throws {
            system.answer = .waits
            let task = Task { try await mount(smb("nas")) }
            try await waitUntil { !system.mounts.values.isEmpty }
            task.cancel()
            await #expect(throws: VFSError.cancelled) { try await task.value }
            try await waitUntil { system.cancels.values == [true] }
        }

        /// The volume of a server that has gone can block for long.
        @Test func cancellingEndsALookupThatIsBlocked() async throws {
            let isBlocked = Recorder<Bool>()
            let release = DispatchSemaphore(value: 0)
            system.onLookup = {
                isBlocked.append(true)
                release.wait()
            }
            let task = Task { try await mount(smb("nas")) }
            try await waitUntil { !isBlocked.values.isEmpty }
            task.cancel()
            await #expect(throws: VFSError.cancelled) { try await task.value }
            release.signal()
            #expect(system.mounts.values.isEmpty)
        }

        @Test func aCancelledTaskMountsNothing() async {
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await mount(smb("nas"))
            }
            await #expect(throws: VFSError.cancelled) { try await task.value }
            #expect(system.mounts.values.isEmpty)
        }

        /// A second end would trap in the continuation. NetFS must not get a request that it has completed.
        @Test func aCompletionAtTheTimeOfACancelEndsTheWaitOnce() async throws {
            for _ in 0..<100 {
                let system = ShareSystemDouble()
                system.answer = .waits
                let task = Task { try await NetworkShareMounter(system: system).mount(smb("nas")) }
                try await waitUntil { !system.mounts.values.isEmpty }
                async let completed: Void = system.complete(0, ["/Volumes/x"])
                task.cancel()
                await completed
                let result = await task.result
                switch result {
                case .success(let mountPoint): #expect(try mountPoint == path("x"))
                case .failure(let error): #expect(error as? VFSError == .cancelled)
                }
                #expect(system.cancelsAfterCompletion.values.isEmpty)
            }
        }

        @Test func aCancelBehindACompletionReachesNobody() async throws {
            system.answer = .waits
            let task = Task { try await mount(smb("nas")) }
            try await waitUntil { !system.mounts.values.isEmpty }
            let queue = try #require(system.queue)
            queue.suspend()
            system.complete(0, ["/Volumes/x"])
            task.cancel()
            queue.resume()
            await #expect(throws: VFSError.cancelled) { try await task.value }
            await withCheckedContinuation { done in queue.async { done.resume() } }
            #expect(system.cancels.values.isEmpty)
        }

        private func path(_ volume: String) throws -> VFSPath {
            try VFSPath.root.appending("Volumes").appending(volume)
        }
    }

    private func smb(
        _ host: String, port: UInt16? = nil, share: String = "cfmtest", user: String? = nil
    ) -> ConnectionSpec {
        var connection = ConnectionSpec(protocol: .smb, host: host)
        var options = SMBOptions()
        options.share = share
        connection.options = .smb(options)
        connection.port = port
        connection.user = user
        return connection
    }

    /// NetFS without a server. It keeps the promises that `NetFS.h` makes.
    private final class ShareSystemDouble: ShareSystem {
        struct Mount: Equatable {
            let address: String
            let user: String?
            let isOnMainThread: Bool
        }

        enum Answer {
            case completes(Int32, [String])
            case fails(Int32)
            case waits
        }

        private struct State {
            var shares: [(path: VFSPath, address: URL)] = []
            var answer = Answer.waits
            var onMount: @Sendable (ShareSystemDouble) -> Void = { _ in }
            var onLookup: @Sendable () -> Void = {}
            var pending: (queue: DispatchQueue, completion: @Sendable (Int32, [String]) -> Void)?
        }

        let mounts = Recorder<Mount>()
        let cancels = Recorder<Bool>()
        let cancelsAfterCompletion = Recorder<Bool>()
        private let state = Mutex(State())
        private let hasCompleted = Atomic(false)

        var shares: [(path: VFSPath, address: URL)] {
            get { state.withLock { $0.shares } }
            set { state.withLock { $0.shares = newValue } }
        }
        var answer: Answer {
            get { state.withLock { $0.answer } }
            set { state.withLock { $0.answer = newValue } }
        }
        var onMount: @Sendable (ShareSystemDouble) -> Void {
            get { state.withLock { $0.onMount } }
            set { state.withLock { $0.onMount = newValue } }
        }

        var queue: DispatchQueue? { state.withLock { $0.pending?.queue } }

        var onLookup: @Sendable () -> Void {
            get { state.withLock { $0.onLookup } }
            set { state.withLock { $0.onLookup = newValue } }
        }

        func mountedShares() -> [(path: VFSPath, address: URL)] {
            onLookup()
            return shares
        }

        func mount(
            _ address: URL, user: String?, on queue: DispatchQueue,
            completion: @escaping @Sendable (Int32, [String]) -> Void
        ) -> (status: Int32, cancel: @Sendable () -> Void) {
            onMount(self)
            state.withLock { $0.pending = (queue, completion) }
            mounts.append(
                Mount(address: address.absoluteString, user: user, isOnMainThread: pthread_main_np() != 0))
            let cancel: @Sendable () -> Void = { [self] in
                cancels.append(true)
                if hasCompleted.load(ordering: .sequentiallyConsistent) { cancelsAfterCompletion.append(true) }
                state.withLock { $0.pending = nil }
            }
            switch answer {
            case .fails(let status): return (status, cancel)
            case .completes(let status, let mountPoints): complete(status, mountPoints)
            case .waits: break
            }
            return (0, cancel)
        }

        func complete(_ status: Int32, _ mountPoints: [String]) {
            guard let queue = state.withLock({ $0.pending?.queue }) else { return }
            queue.async { [self] in
                guard let pending = state.withLock({ $0.pending.take() }) else { return }
                hasCompleted.store(true, ordering: .sequentiallyConsistent)
                pending.completion(status, mountPoints)
            }
        }
    }
#endif
