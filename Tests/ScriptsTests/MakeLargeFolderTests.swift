import Foundation
import Testing

/// Runs `scripts/make-large-folder` in a temporary directory.
struct Unit_App_MakeLargeFolder {
    private let script = repository.appending(path: "scripts/make-large-folder")

    @Test("It creates the folder with exactly the asked number of files, and refuses one that exists")
    func createsFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cfm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = try run(script, [directory.path, "25"])
        #expect(first.status == 0, "\(first.output)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 25)

        let second = try run(script, [directory.path, "30"])
        #expect(second.status != 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 25)
    }

    @Test(
        "Wrong arguments print the usage and create nothing",
        arguments: [[], ["new"], ["new", "0"], ["new", "-1"], ["new", "ten"], ["new", "1", "2"]])
    func wrongArguments(arguments: [String]) throws {
        let parent = FileManager.default.temporaryDirectory.appending(path: "cfm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: parent) }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        let inside = arguments.map { $0 == "new" ? parent.appending(path: "new").path : $0 }

        let result = try run(script, inside)

        #expect(result.status != 0)
        #expect(result.output.contains("usage:"), "\(result.output)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path).isEmpty)
    }
}
