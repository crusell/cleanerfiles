import Foundation
import TestSupport
import Testing
import VFS

@testable import EngineService

/// What the engine remembers of a server without SFTP (protocols.md section 4.2).
@Suite(.tags(.unit))
struct Unit_Engine_NoSFTPMemory {
    private let spec = ConnectionSpec(name: "n", protocol: .sftp, host: "h")

    @Test func aRememberedConnectionIsKnownUntilItsLoginChanges() {
        let memory = NoSFTPMemory()
        #expect(!memory.remembers(spec))
        memory.remember(spec)
        var renamed = spec
        renamed.name = "other"
        renamed.isFavourite = true
        #expect(memory.remembers(renamed))

        var moved = spec
        moved.port = 2222
        #expect(!memory.remembers(moved))
        // Forgotten, also for the login that it had.
        #expect(!memory.remembers(spec))
    }

    @Test func eachConnectionIsRememberedOnItsOwn() {
        let memory = NoSFTPMemory()
        memory.remember(spec)
        #expect(!memory.remembers(ConnectionSpec(name: "n", protocol: .sftp, host: "h")))
    }
}
