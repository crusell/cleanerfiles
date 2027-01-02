import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

@Suite(.tags(.unit, .app))
struct Unit_App_TypedPath {
    private func expect(
        _ text: String, _ start: TypedPath.Start, ascents: Int = 0, _ names: [String],
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let path = try #require(TypedPath(text), sourceLocation: sourceLocation)
        #expect(path.start == start, sourceLocation: sourceLocation)
        #expect(path.ascents == ascents, sourceLocation: sourceLocation)
        #expect(path.names == names, sourceLocation: sourceLocation)
    }

    @Test("An absolute path starts at the root, any other at the current folder")
    func starts() throws {
        try expect("/", .root, [])
        try expect("/a/b", .root, ["a", "b"])
        try expect("a", .folder, ["a"])
        try expect("a/b", .folder, ["a", "b"])
    }

    @Test("Only a text from the root or the home folder is a path by itself")
    func absolute() throws {
        let home = try VFSPath(components: ["Users", "me"].map { FileName(raw: Data($0.utf8)) })
        for (text, path) in [
            ("/a/../b", "/b"), ("/", "/"), ("~", "/Users/me"), ("~/x", "/Users/me/x"), ("x", nil), ("/..", nil),
            ("~/..", nil), ("", nil),
        ] {
            #expect(TypedPath.absolute(text, homeFolder: home)?.typed == path, "\(text)")
        }
    }

    @Test("~ is the home folder, and ~x is a name")
    func home() throws {
        try expect("~", .home, [])
        try expect("~/", .home, [])
        try expect("~/x", .home, ["x"])
        try expect("~x", .folder, ["~x"])
        try expect("a/~", .folder, ["a", "~"])
    }

    @Test(". and .. are resolved in the text")
    func dots() throws {
        try expect(".", .folder, [])
        try expect("./a/.", .folder, ["a"])
        try expect("a/b/../c", .folder, ["a", "c"])
        try expect("..", .folder, ascents: 1, [])
        try expect("../../a", .folder, ascents: 2, ["a"])
        try expect("a/../..", .folder, ascents: 1, [])
        try expect("a/../../b", .folder, ascents: 1, ["b"])
        try expect("~/..", .home, ascents: 1, [])
        try expect("/a/../../b", .root, ascents: 1, ["b"])
        try expect("...", .folder, ["..."])
    }

    @Test("Repeated and trailing slashes count once")
    func slashes() throws {
        try expect("//a///b//", .root, ["a", "b"])
        try expect("a/", .folder, ["a"])
        try expect("~//x/", .home, ["x"])
    }

    @Test("Names keep their spaces and letters, and only the text around them is trimmed")
    func names() throws {
        try expect("/My Folder/ a /blå", .root, ["My Folder", " a ", "blå"])
        try expect(" \n\t/a b \r\n", .root, ["a b"])
    }

    @Test("An empty text is no path", arguments: ["", "   ", " \n\t "])
    func empty(_ text: String) {
        #expect(TypedPath(text) == nil)
    }

    @Test("The text of a path reads back as that path")
    func typed() throws {
        #expect(VFSPath.root.typed == "/")
        for names in [[], ["a"], ["My Folder", "blå", "~x", ".hidden"]] {
            let path = try VFSPath(components: names.map(name))
            try expect(path.typed, .root, names)
        }
        #expect(try VFSPath(components: [name("a"), name("b")]).typed == "/a/b")
    }
}
