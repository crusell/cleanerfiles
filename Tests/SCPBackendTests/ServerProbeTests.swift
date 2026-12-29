import Foundation
import SCPBackend
import TestSupport
import Testing
import VFS

/// Stands in for the line that M7-T09 settles: it has the two characters that a login shell can eat.
private let fixed = #"CFM \ ! quoting"#
private let noShell = VFSError.unsupported(operation: "POSIX shell")
private let noSCP = VFSError.unsupported(operation: "scp on server")

@Suite(.tags(.unit, .ssh))
struct Unit_SCP_ServerProbe {
    @Test(arguments: [
        (0, 0, 0, ListingVariant.gnu), (0, 2, 2, .gnu), (2, 0, 0, .bsd), (2, 0, 2, .bsd), (2, 2, 0, .busybox),
        (2, 1, 127, .plain),
    ])
    func theFirstListingThatWorksIsChosen(gnu: Int, bsd: Int, busybox: Int, expected: ListingVariant) throws {
        let output = transcript(statuses: ["gnu=\(gnu)", "bsd=\(bsd)", "busybox=\(busybox)", "df=0"])
        #expect(try probe(output).listing == expected)
    }

    @Test(arguments: [("0", true), ("1", false), ("127", false)])
    func dfTellsWhetherThereIsFreeSpace(status: String, expected: Bool) throws {
        let output = transcript(statuses: ["gnu=0", "bsd=0", "busybox=0", "df=\(status)"])
        #expect(try probe(output).hasFreeSpace == expected)
    }

    @Test(arguments: [
        #"CFM  ! quoting"#, #"CFM \  quoting"#, #"CFM \\ ! quoting"#, #"CFM \ \! quoting"#,
        #"CFM \ ! quoting "#, #" CFM \ ! quoting"#, "",
    ])
    func aChangedFixedStringMeansNoPOSIXShell(line: String) {
        #expect(throws: noShell) { try probe(transcript(echo: line)) }
    }

    @Test(arguments: [
        "", "\n", "Unknown command.\n", "CFM-PROBE-1", "CFM-PROBE-1\n", "xCFM-PROBE-1\n\(fixed)\n",
        "CFM-PROBE-1 \n\(fixed)\n", "CFM-PROBE-1\r\n\(fixed)\r\n", "\(fixed)\n/usr/bin/scp\ngnu=0\n",
    ])
    func withoutTheMarkerAndTheStringThereIsNoPOSIXShell(output: String) {
        #expect(throws: noShell) { try probe(Data(output.utf8)) }
    }

    @Test func textBeforeTheMarkerIsIgnored() throws {
        var output = Data("Welcome\n\n\(fixed)\ngnu=2\n/not/home\n".utf8)
        output.append(contentsOf: [0xFF, 0x00, 0x0A])
        output.append(transcript())
        #expect(try probe(output) == probe(transcript()))
    }

    @Test(arguments: [[], [""], ["", ""]])
    func noSCPIsReported(lines: [String]) {
        #expect(throws: noSCP) { try probe(transcript(scp: lines)) }
    }

    /// Without a shell that passes the string through, what follows it says nothing about scp.
    @Test func theShellIsCheckedBeforeSCP() {
        #expect(throws: noShell) { try probe(transcript(echo: "CFM ! quoting", scp: [])) }
    }

    @Test(arguments: [
        ("/", []),
        ("/root", ["root"]),
        ("/home/a user/My Files ", ["home", "a user", "My Files "]),
        ("//home///a/", ["home", "a"]),
        ("/home/a\nb", ["home", "a\nb"]),
        ("/home/a\n", ["home", "a\n"]),
        ("/home/...", ["home", "..."]),
    ])
    func theHomeFolderIsAPath(home: String, components: [String]) throws {
        let result = try probe(transcript(home: Data(home.utf8)))
        #expect(result.home.components.map(\.raw) == components.map { Data($0.utf8) })
    }

    @Test func aHomeOfSlashIsTheRoot() throws {
        #expect(try probe(transcript(home: Data("/".utf8))).home == .root)
    }

    @Test func aHomeKeepsBytesThatAreNotUTF8() throws {
        let name: [UInt8] = [0x63, 0x61, 0x66, 0xE9, 0xFF]
        let result = try probe(transcript(home: Data([0x2F] + name)))
        #expect(result.home.components.map(\.raw) == [Data(name)])
    }

    /// As `pwd` prints it, the home folder ends with a newline; a caller may have removed it.
    @Test func theFinalNewlineCanBeMissing() throws {
        let output = transcript()
        #expect(try probe(output.dropLast()) == probe(output))
    }

    @Test func aSliceOfALargerBufferIsRead() throws {
        let output = transcript()
        #expect(try probe((Data("noise".utf8) + output).dropFirst(5)) == probe(output))
    }

    @Test(arguments: [
        // No status lines, or not all of them.
        [], ["gnu=0"], ["gnu=0", "bsd=0", "busybox=0"], ["bsd=0", "busybox=0", "df=0"],
        ["gnu=0", "busybox=0", "df=0"],
        // In another order, or with something between them.
        ["gnu=0", "busybox=0", "bsd=0", "df=0"], ["gnu=0", "", "bsd=0", "busybox=0", "df=0"],
        // A status that is not a decimal number.
        ["gnu=", "bsd=0", "busybox=0", "df=0"], ["gnu=zz", "bsd=0", "busybox=0", "df=0"],
        ["gnu=0", "bsd=-0", "busybox=0", "df=0"], ["gnu=0", "bsd=0", "busybox= 0", "df=0"],
        ["gnu=0", "bsd=0", "busybox=0", "df=0zz"],
    ])
    func brokenStatusLinesAreAViolation(statuses: [String]) {
        expectViolation(transcript(statuses: statuses))
    }

    @Test(arguments: [
        "", "\n", "zz", "zz/home", "~", "\n/zz", "/zz/..", "/zz/./a", "/../zz", "/zz\u{0}",
    ])
    func aHomeThatIsNoAbsolutePathIsAViolation(home: String) {
        expectViolation(transcript(home: Data(home.utf8)))
    }

    @Test func outputThatEndsAtTheLastStatusIsAViolation() {
        expectViolation(Data("CFM-PROBE-1\n\(fixed)\n/usr/bin/scp\ngnu=0\nbsd=0\nbusybox=0\ndf=0".utf8))
    }

    @Test func outputOf64KiBIsTheLongest() throws {
        let size = 64 * 1024
        let padding = size - transcript().count
        let longest = Data(repeating: UInt8(ascii: "\n"), count: padding) + transcript()
        #expect(longest.count == size)
        #expect(try probe(longest) == probe(transcript()))
        expectViolation(Data([0x0A]) + longest)
    }
}

private func probe(_ output: Data) throws -> ServerProbe {
    try ServerProbe(output: output, fixedString: fixed)
}

/// What the probe prints on a server that has everything; `home` is followed by the newline of `pwd`.
private func transcript(
    echo: String = fixed, scp: [String] = ["/usr/bin/scp"],
    statuses: [String] = ["gnu=0", "bsd=2", "busybox=1", "df=0"], home: Data = Data("/root".utf8)
) -> Data {
    let lines = ["CFM-PROBE-1", echo] + scp + statuses
    return Data(lines.map { $0 + "\n" }.joined().utf8) + home + Data("\n".utf8)
}

/// The text is fixed: nothing that the server sent is in it. The inputs mark their own text with `zz`.
private func expectViolation(_ output: Data, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(sourceLocation: sourceLocation) {
        try probe(output)
    } throws: { error in
        guard case .protocolViolation(let detail) = error as? VFSError else { return false }
        return !detail.isEmpty && !detail.contains("zz")
    }
}
