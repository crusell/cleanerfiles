import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

/// A folder for one test, with a Drops folder in it that does not exist yet.
private final class Scratch: Sendable {
    let root = FileManager.default.temporaryDirectory.appending(path: "staging-\(UUID().uuidString)")
    var drops: URL { root.appending(path: "Drops") }

    init() throws { try makeFolder(root) }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// A staging folder that no instance has made, with a file in it.
    func staged(_ name: String = UUID().uuidString) throws -> URL {
        let url = drops.appending(path: name)
        try makeFolder(url)
        try Data("x".utf8).write(to: url.appending(path: "file"))
        return url
    }
}

private func makeFolder(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
}

private func write(_ url: URL) throws { try Data("x".utf8).write(to: url) }

private func link(_ url: URL, to target: URL) throws {
    try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
}

/// Whether there is an item, also a link that leads nowhere.
private func exists(_ url: URL) -> Bool {
    (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
}

extension DropStaging.Folder {
    fileprivate var mark: URL { url.appendingPathExtension("job") }
}

@Suite(.tags(.unit, .app))
struct Unit_App_PromiseStaging {
    // MARK: - Making and receiving

    @Test("A staging folder is new, empty and only for the user")
    func makesFolder() async throws {
        let scratch = try Scratch()
        let staging = DropStaging(directory: scratch.drops)
        #expect(!exists(scratch.drops))

        let first = try await staging.makeFolder()
        let second = try await staging.makeFolder()
        #expect(first.id != second.id)
        #expect(first.url.path == scratch.drops.path + "/" + first.id.uuidString)
        #expect(try FileManager.default.contentsOfDirectory(atPath: first.url.path).isEmpty)
        let attributes = try FileManager.default.attributesOfItem(atPath: first.url.path)
        #expect(attributes[.posixPermissions] as? Int == 0o700)
    }

    @Test("No folder is made when Drops is a link")
    func makesNothingThroughLink() async throws {
        let scratch = try Scratch()
        let elsewhere = scratch.root.appending(path: "elsewhere")
        try makeFolder(elsewhere)
        try link(scratch.drops, to: elsewhere)

        await #expect(throws: VFSError.self) { try await DropStaging(directory: scratch.drops).makeFolder() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
    }

    @Test("What was received is found, in the order of the receivers, and what is missing is left out")
    func receives() async throws {
        let scratch = try Scratch()
        let staging = DropStaging(directory: scratch.drops)
        let folder = try await staging.makeFolder()
        let urls = ["b å.txt", "a", "missing"].map { folder.url.appending(path: $0) }
        try write(urls[0])
        try makeFolder(urls[1])

        let received = await staging.received(urls + [urls[0]], in: folder)
        #expect(received.map(\.typed) == [urls[0].path, folder.url.path + "/a"])
    }

    @Test("A received link stays a link, also one that leads nowhere")
    func receivesLinks() async throws {
        let scratch = try Scratch()
        let staging = DropStaging(directory: scratch.drops)
        let folder = try await staging.makeFolder()
        let outside = scratch.root.appending(path: "outside")
        try write(outside)
        let links = ["good", "broken"].map { folder.url.appending(path: $0) }
        try link(links[0], to: outside)
        try link(links[1], to: scratch.root.appending(path: "nothing"))

        #expect(await staging.received(links, in: folder).map(\.typed) == links.map(\.path))
    }

    @Test("A name that leaves the folder is refused")
    func refusesEscapes() async throws {
        let scratch = try Scratch()
        let staging = DropStaging(directory: scratch.drops)
        let folder = try await staging.makeFolder()
        let other = try await staging.makeFolder()
        try write(scratch.root.appending(path: "outside"))
        try write(scratch.drops.appending(path: "beside"))
        try write(other.url.appending(path: "file"))
        try write(folder.url.appending(path: "file"))
        try makeFolder(folder.url.appending(path: "sub"))
        try write(folder.url.appending(path: "sub/file"))
        try link(folder.url.appending(path: "out"), to: scratch.root)

        let base = folder.url.absoluteString
        let escapes = [
            "..", ".", "", "../beside", "../../outside", "%2E%2E/beside", "..%2Fbeside", "sub/file", "sub%2Ffile",
            "sub/../file", "out/outside", "../\(other.id.uuidString)/file", "../\(folder.id.uuidString)/file",
        ]
        for escape in escapes {
            let url = try #require(URL(string: base + escape))
            #expect(await staging.received([url], in: folder).isEmpty, "\(escape)")
        }
        let elsewhere = [
            scratch.root.appending(path: "outside"), other.url.appending(path: "file"), URL(filePath: "/"),
            try #require(URL(string: "https://example.com" + folder.url.path + "/file")),
            try #require(URL(string: "file")),
        ]
        #expect(await staging.received(elsewhere, in: folder).isEmpty)
    }

    @Test("Nothing is received from a folder that was replaced by a link")
    func refusesReplacedFolder() async throws {
        let scratch = try Scratch()
        let staging = DropStaging(directory: scratch.drops)
        let folder = try await staging.makeFolder()
        let elsewhere = scratch.root.appending(path: "elsewhere")
        try makeFolder(elsewhere)
        try write(elsewhere.appending(path: "file"))
        try FileManager.default.removeItem(at: folder.url)
        try link(folder.url, to: elsewhere)

        #expect(await staging.received([folder.url.appending(path: "file")], in: folder).isEmpty)
        await staging.discard(folder)
        await staging.notSubmitted(folder)
        #expect(exists(elsewhere.appending(path: "file")))
    }

    // MARK: - The job

    @Test("A job that was not taken leaves neither folder nor mark")
    func notSubmitted() async throws {
        let scratch = try Scratch()
        let staging = DropStaging(directory: scratch.drops)
        let folder = try await staging.makeFolder()
        try write(folder.url.appending(path: "file"))
        try await staging.willSubmit(folder)
        #expect(exists(folder.mark))

        await staging.notSubmitted(folder)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.drops.path).isEmpty)
    }

    @Test("After the job an empty folder goes with its mark, and one with files keeps it")
    func finished() async throws {
        let scratch = try Scratch()
        let staging = DropStaging(directory: scratch.drops)
        let empty = try await staging.makeFolder()
        let full = try await staging.makeFolder()
        try write(full.url.appending(path: "file"))
        for folder in [empty, full] {
            try await staging.willSubmit(folder)
            await staging.finished(folder)
        }
        #expect(!exists(empty.url) && !exists(empty.mark))
        #expect(exists(full.url.appending(path: "file")) && exists(full.mark))

        await DropStaging(directory: scratch.drops).removeAbandoned()
        #expect(exists(full.url.appending(path: "file")))
    }

    @Test("A drop that did not come removes its folder, but never one with a mark or of another instance")
    func discard() async throws {
        let scratch = try Scratch()
        let staging = DropStaging(directory: scratch.drops)
        let unmarked = try await staging.makeFolder()
        let marked = try await staging.makeFolder()
        let foreign = try await DropStaging(directory: scratch.drops).makeFolder()
        try write(unmarked.url.appending(path: "file"))
        try await staging.willSubmit(marked)
        for folder in [unmarked, marked, foreign] { await staging.discard(folder) }
        #expect(!exists(unmarked.url))
        #expect(exists(marked.url))
        #expect(exists(foreign.url))
    }

    // MARK: - At launch

    @Test("A staging folder whose job never started is removed at launch")
    func removesAbandoned() async throws {
        let scratch = try Scratch()
        let made = try await DropStaging(directory: scratch.drops).makeFolder()
        let outside = scratch.root.appending(path: "outside")
        try write(outside)
        try link(made.url.appending(path: "link"), to: outside)
        let byHand = try scratch.staged()

        await DropStaging(directory: scratch.drops).removeAbandoned()
        #expect(!exists(made.url))
        #expect(!exists(byHand))
        #expect(exists(outside))
    }

    @Test("Everything else is kept at launch")
    func keepsTheRest() async throws {
        let scratch = try Scratch()
        let earlier = DropStaging(directory: scratch.drops)
        let marked = try await earlier.makeFolder()
        try await earlier.willSubmit(marked)
        let linkMarked = try scratch.staged()
        try link(linkMarked.appendingPathExtension("job"), to: scratch.root.appending(path: "nothing"))
        let named = try scratch.staged("Photos")
        let lowercase = try scratch.staged(UUID().uuidString.lowercased())
        let suffixed = try scratch.staged(UUID().uuidString + "x")
        let file = scratch.drops.appending(path: UUID().uuidString)
        try write(file)
        let target = scratch.root.appending(path: UUID().uuidString)
        try makeFolder(target)
        try write(target.appending(path: "file"))
        let linked = scratch.drops.appending(path: UUID().uuidString)
        try link(linked, to: target)

        let staging = DropStaging(directory: scratch.drops)
        let own = try await staging.makeFolder()
        await staging.removeAbandoned()
        for url in [
            marked.url, marked.mark, linkMarked, named, lowercase, suffixed, file, linked,
            target.appending(path: "file"), own.url,
        ] {
            #expect(exists(url), "\(url.lastPathComponent)")
        }
    }

    @Test("Nothing is removed when Drops is a link, and Drops is not created")
    func keepsBehindLink() async throws {
        let scratch = try Scratch()
        await DropStaging(directory: scratch.drops).removeAbandoned()
        #expect(!exists(scratch.drops))

        let elsewhere = scratch.root.appending(path: "elsewhere")
        let folder = elsewhere.appending(path: UUID().uuidString)
        try makeFolder(folder)
        try link(scratch.drops, to: elsewhere)
        await DropStaging(directory: scratch.drops).removeAbandoned()
        #expect(exists(folder))
    }
}
