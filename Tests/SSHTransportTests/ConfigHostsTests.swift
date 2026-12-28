import Foundation
import SSHTransport
import TestSupport
import Testing

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

@Suite(.tags(.unit, .ssh)) struct Unit_SSH_ConfigHosts {
    /// A temporary directory used as the home directory; the real `~/.ssh` is never touched.
    private struct Home {
        let path: String

        init() throws {
            path =
                FileManager.default.temporaryDirectory
                .appendingPathComponent("cfm-config-hosts-\(UUID().uuidString)").path
            try FileManager.default.createDirectory(atPath: path + "/.ssh", withIntermediateDirectories: true)
        }

        /// `name` is relative to `.ssh` unless it is absolute.
        func url(_ name: String) -> String {
            name.hasPrefix("/") ? name : path + "/.ssh/" + name
        }

        func write(_ name: String, _ contents: String) throws {
            try write(name, Data(contents.utf8))
        }

        func write(_ name: String, _ contents: Data) throws {
            let file = URL(fileURLWithPath: url(name))
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: file)
        }

        func remove() {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    /// Runs the discovery off this thread, so that a blocked read or an endless loop fails the test instead of hanging it.
    /// It gets a thread of its own: on a machine with few cores the other tests can block every thread of a dispatch queue.
    private static func aliasesWithWatchdog(_ home: Home) -> [String]? {
        let done = DispatchSemaphore(value: 0)
        let outcome = Recorder<[String]>()
        let path = home.path
        Thread.detachNewThread {
            outcome.append(SSHConfigHosts.aliases(homeDirectory: path))
            done.signal()
        }
        guard done.wait(timeout: .now() + 10) == .success else {
            Issue.record("aliases(homeDirectory:) did not return within 10 seconds")
            return nil
        }
        return outcome.values.first
    }

    private static func aliases(_ files: [String: String]) throws -> [String] {
        let home = try Home()
        defer { home.remove() }
        for (name, contents) in files {
            try home.write(name, contents)
        }
        return SSHConfigHosts.aliases(homeDirectory: home.path)
    }

    @Test func missingConfigGivesNothing() throws {
        #expect(try Self.aliases([:]) == [])
    }

    @Test func wildcardAndNegatedPatternsAreLeftOut() throws {
        let config = """
            Host *
              User someone
            Host a !b *.c d
              HostName hidden.example
              Port 2222
              IdentityFile ~/.ssh/key
            Host web? ?x !y
            Host e
            """
        #expect(try Self.aliases(["config": config]) == ["a", "d", "e"])
        // A combining mark must not hide the wildcard before it.
        #expect(try Self.aliases(["config": "Host x*\u{301} ?\u{301} !\u{301} f\n"]) == ["f"])
    }

    @Test func aliasesAreUniqueAndInOrderOfFirstAppearance() throws {
        let config = """
            Host b a
            Include more
            Host c a
            """
        #expect(try Self.aliases(["config": config, "more": "Host d b\nHost e\n"]) == ["b", "a", "d", "e", "c"])
    }

    @Test func syntaxVariants() throws {
        let config = [
            "# Host commented",
            "",
            "   \t ",
            "HOST a",
            "host=b",
            "Host = c",
            "\thOsT \"d\" e # f",
            "Host g#h",
            "Host \"unbalanced i",
            "Host j \"\"",
            "Hostname k",
            "Host",
            "Host = ",
            "Host l",
        ].joined(separator: "\r\n")
        #expect(try Self.aliases(["config": config]) == ["a", "b", "c", "d", "e", "g#h", "j", "l"])
    }

    /// The quoting rules of OpenSSH: a backslash escapes a quote, a backslash and, outside quotes, a space.
    @Test func quotesAndEscapes() throws {
        let config = #"""
            Host 'a' b'c'd 'e"f' "g'h"
            Host i\"j k\'l m\\n o\p
            Host 'unbalanced
            Include 'single quoted' escaped\ space "in \"double\""
            """#
        let files = [
            "config": config, "single quoted": "Host q\n", "escaped space": "Host r\n", #"in "double""#: "Host s\n",
        ]
        #expect(
            try Self.aliases(files) == ["a", "bcd", #"e"f"#, "g'h", #"i"j"#, "k'l", #"m\n"#, #"o\p"#, "q", "r", "s"])
    }

    @Test func bytesThatAreNotUTF8LoseNothingElse() throws {
        let home = try Home()
        defer { home.remove() }
        var config = Data("Host a\n# caf".utf8)
        config.append(contentsOf: [0xE9, 0xFF, 0x0A])
        config.append(Data("Host b\n".utf8))
        try home.write("config", config)
        #expect(SSHConfigHosts.aliases(homeDirectory: home.path) == ["a", "b"])
    }

    @Test func includeForms() throws {
        let home = try Home()
        defer { home.remove() }
        try home.write(
            "config",
            """
            Include relative sub/nested
            include=~/tilde
            INCLUDE = "\(home.path)/absolute" "with space"
            Include conf.d/*.conf missing missing/*
            Include # nothing
            Host last
            """)
        try home.write("relative", "Host relative\n")
        // Relative paths are taken from ~/.ssh also in a nested file.
        try home.write("sub/nested", "Include sibling\n")
        try home.write("sibling", "Host sibling\n")
        try home.write("sub/sibling", "Host wrong\n")
        try home.write(home.path + "/tilde", "Host tilde\n")
        try home.write(home.path + "/absolute", "Host absolute\n")
        try home.write("with space", "Host spaced\n")
        try home.write("conf.d/20.conf", "Host twenty\n")
        try home.write("conf.d/10.conf", "Host ten\n")
        try home.write("conf.d/other.txt", "Host wrong\n")
        #expect(
            SSHConfigHosts.aliases(homeDirectory: home.path)
                == ["relative", "sibling", "tilde", "absolute", "spaced", "ten", "twenty", "last"])
    }

    @Test(arguments: ["a[b]*?", "a*\u{301}"])
    func homeDirectoryIsNotReadAsAGlobPattern(name: String) throws {
        let root = try Home()
        defer { root.remove() }
        // A pattern would match this directory as well, and it sorts first.
        try root.write(root.path + "/a!\u{301}/.ssh/more", "Host other\n")
        let path = "\(root.path)/\(name)"
        try root.write(path + "/.ssh/config", "Include more\n")
        try root.write(path + "/.ssh/more", "Host a\n")
        #expect(SSHConfigHosts.aliases(homeDirectory: path) == ["a"])
    }

    @Test func includedSymlinkIsFollowedAndOtherFileTypesAreSkipped() throws {
        let home = try Home()
        defer { home.remove() }
        try home.write("config", "Include directory link /dev/null /dev/zero locked\nHost a\n")
        try home.write("directory/inner", "Host wrong\n")
        try home.write("target", "Host linked\n")
        try FileManager.default.createSymbolicLink(
            atPath: home.url("link"), withDestinationPath: home.url("target"))
        try home.write("locked", "")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: home.url("locked"))
        #expect(Self.aliasesWithWatchdog(home) == ["linked", "a"])
    }

    /// `Host hN` in the file at depth N, the main file being depth 0.
    private static func writeChain(_ home: Home, to last: Int) throws {
        for depth in 0...last {
            let name = depth == 0 ? "config" : "f\(depth)"
            let include = depth == last ? "" : "Include f\(depth + 1)\n"
            try home.write(name, "Host h\(depth)\n" + include)
        }
    }

    @Test func filesAreReadToDepthSixteen() throws {
        let home = try Home()
        defer { home.remove() }
        try Self.writeChain(home, to: 17)
        #expect(SSHConfigHosts.aliases(homeDirectory: home.path) == (0...16).map { "h\($0)" })
    }

    @Test func fileFirstReachedAtTheLimitIsReadAgainFromNearerTheTop() throws {
        let home = try Home()
        defer { home.remove() }
        try Self.writeChain(home, to: 15)
        try home.write("f15", "Host h15\nInclude x\n")
        try home.write("config", "Host h0\nInclude f1\nInclude x\n")
        try home.write("x", "Host x\nInclude y\n")
        try home.write("y", "Host y\n")
        #expect(SSHConfigHosts.aliases(homeDirectory: home.path) == (0...15).map { "h\($0)" } + ["x", "y"])
    }

    @Test func fileThatIncludesItselfEnds() throws {
        let home = try Home()
        defer { home.remove() }
        try home.write("config", "Host a\nInclude config config\nInclude conf*\nHost b\n")
        #expect(Self.aliasesWithWatchdog(home) == ["a", "b"])
    }

    @Test func filesThatIncludeEachOtherTwiceEnd() throws {
        let home = try Home()
        defer { home.remove() }
        try home.write("config", "Host a\nInclude other\nInclude other\n")
        try home.write("other", "Host b\nInclude config\nInclude config\n")
        #expect(Self.aliasesWithWatchdog(home) == ["a", "b"])
    }

    @Test func matchBlocksAreSkippedAndNothingIsExecuted() throws {
        let home = try Home()
        defer { home.remove() }
        let marker = home.path + "/executed"
        try home.write(
            "config",
            """
            Host a
            match exec "touch '\(marker)'"
              Include hidden
              User someone
            MATCH all
              Include hidden
            Host b
              Include shown
            """)
        try home.write("hidden", "Host wrong\n")
        try home.write("shown", "Host c\n")
        #expect(SSHConfigHosts.aliases(homeDirectory: home.path) == ["a", "b", "c"])
        #expect(!FileManager.default.fileExists(atPath: marker))
    }

    @Test func matchAtTheEndOfAnIncludedFileDoesNotHideWhatFollows() throws {
        let files = [
            "config": "Include ends-in-match\nInclude after\nHost b\n",
            "ends-in-match": "Host a\nMatch all\n  Include hidden\n",
            "after": "Include deeper\nHost c\n",
            "deeper": "Host d\n",
            "hidden": "Host wrong\n",
        ]
        #expect(try Self.aliases(files) == ["a", "d", "c", "b"])
    }

    @Test func includedFIFODoesNotBlock() throws {
        let home = try Home()
        defer { home.remove() }
        let fifo = home.url("pipe")
        try #require(mkfifo(fifo, 0o600) == 0)
        try home.write("config", "Include pipe pip?\nHost a\n")
        let found = Self.aliasesWithWatchdog(home)
        if found == nil {
            // Releases a reader that is blocked in open().
            let descriptor = open(fifo, O_RDWR | O_NONBLOCK)
            if descriptor >= 0 { close(descriptor) }
        }
        #expect(found == ["a"])
    }
}
