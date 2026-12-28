import Foundation
import TestSupport
import Testing

@Suite(.tags(.unit, .vfs))
struct Unit_VFS_Fixtures {
    @Test func readmeIsReadable() throws {
        let text = String(decoding: try Fixtures.data("README.md"), as: UTF8.self)
        #expect(text.contains("listings/"))
        #expect(try Fixtures.url("README.md").lastPathComponent == "README.md")
    }

    @Test func missingPathThrows() {
        #expect(throws: (any Error).self) { try Fixtures.url("no/such/file") }
        #expect(throws: (any Error).self) { try Fixtures.data("no/such/file") }
    }
}
