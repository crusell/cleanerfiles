import Foundation
import LocalFS
import Testing
import VFS

@Suite(.tags(.unit, .local))
struct Unit_Local_MakeName {
    private let fileSystem = LocalFS()

    /// 255 bytes in one-byte and in two-byte characters, and both forms of "é".
    @Test(arguments: [
        "a", ".hidden", "a:b", String(repeating: "n", count: 255), String(repeating: "\u{E9}", count: 127) + "n",
        "\u{E9}", "e\u{301}",
    ])
    func aNameKeepsItsBytes(_ text: String) async throws {
        #expect(try await fileSystem.makeName(text).raw == Data(text.utf8))
    }

    @Test(arguments: [
        "", ".", "..", "a/b", "a\0b", String(repeating: "n", count: 256), String(repeating: "\u{E9}", count: 128),
    ])
    func anInvalidNameIsRefused(_ text: String) async {
        await #expect(throws: VFSError.nameInvalid(text)) { try await fileSystem.makeName(text) }
    }
}
