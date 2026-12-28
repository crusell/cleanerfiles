import Foundation
import TestSupport
import Testing

@Suite(.tags(.unit, .vfs))
struct Unit_VFS_Transcript {
    private typealias Action = Transcript.Action

    @Test func eachStepKindKeepsItsFileLine() throws {
        let transcript = try Transcript(
            name: "t",
            text: """
                # a comment

                C: USER demo
                S: 331 Password required
                D: hello

                # another
                D: close
                C: close
                D: abort
                S: close

                """)
        #expect(transcript.name == "t")
        #expect(transcript.steps.map(\.line) == [3, 4, 5, 8, 9, 10, 11])
        #expect(
            transcript.steps.map(\.action) == [
                .expect("USER demo"), .send(.control, "331 Password required"), .send(.data, "hello"),
                .close(.data), .expect("close"), .abort(.data), .close(.control),
            ])
        #expect(transcript.steps.allSatisfy { $0.delay == .zero && $0.fragment == nil })
    }

    @Test func textAfterOneSpaceIsVerbatim() throws {
        let transcript = try Transcript(name: "t", text: "S: 211-Features:\nS:  UTF8  \nS:none\nD:   x\nS:\n")
        #expect(
            transcript.steps.map(\.action) == [
                .send(.control, "211-Features:"), .send(.control, " UTF8  "), .send(.control, "none"),
                .send(.data, "  x"), .send(.control, ""),
            ])
    }

    /// Swift treats CR LF as one `Character`, so a split by characters would not see the line end.
    @Test func carriageReturnDoesNotHideALineEnd() throws {
        let transcript = try Transcript(name: "t", text: "S: a\r\nS: b")
        #expect(transcript.steps.map(\.action) == [.send(.control, "a\r"), .send(.control, "b")])
        #expect(transcript.steps.map(\.line) == [1, 2])
    }

    @Test(arguments: ["S[delay=20,fragment=3]: x", "S[fragment=3,delay=20]: x", "D[delay=20,fragment=3]: x"])
    func optionsInEitherOrder(text: String) throws {
        let step = try #require(try Transcript(name: "t", text: text).steps.first)
        #expect(step.delay == .milliseconds(20))
        #expect(step.fragment == 3)
        #expect(step.action == .send(text.hasPrefix("D") ? .data : .control, "x"))
    }

    @Test func delayIsAllowedOnCloseAndAbort() throws {
        let transcript = try Transcript(name: "t", text: "S[delay=5]: close\nD[delay=0]: abort")
        #expect(transcript.steps.map(\.action) == [.close(.control), .abort(.data)])
        #expect(transcript.steps.map(\.delay) == [.milliseconds(5), .zero])
    }

    /// A transfer may outlive the control connection.
    @Test func dataStepsMayFollowTheEndOfTheControlConnection() throws {
        let transcript = try Transcript(name: "t", text: "S: abort\nD: hello\nD: close")
        #expect(transcript.steps.map(\.action) == [.abort(.control), .send(.data, "hello"), .close(.data)])
    }

    @Test(arguments: [
        ("X: hi", 1),
        ("# c\n\nS: ok\nhello", 4),
        ("S hi", 1),
        (" S: indented", 1),
        ("S[delay=1] : x", 1),
        ("S[delay=1: x", 1),
        ("S[speed=1]: x", 1),
        ("S[]: x", 1),
        ("S[delay]: x", 1),
        ("S[delay=]: x", 1),
        ("S[delay=-1]: x", 1),
        ("S[delay=1.5]: x", 1),
        ("S[fragment=0]: x", 1),
        ("S[fragment=many]: x", 1),
        ("C[delay=1]: x", 1),
        ("C: ok\nS[fragment=1]: close", 2),
        ("D[fragment=2]: abort", 1),
        ("S: close\nC: QUIT", 2),
        ("S: abort\nD: hello\nS: 226 Done", 3),
        ("S: close\nS: abort", 2),
        ("", 0),
        ("# only a comment\n\n", 0),
    ])
    func parseErrorNamesTheLine(text: String, line: Int) {
        let error = #expect(throws: Transcript.ParseError.self) { try Transcript(name: "bad", text: text) }
        #expect(error?.transcript == "bad")
        #expect(error?.line == line)
        #expect(error?.reason.isEmpty == false)
    }

    @Test(arguments: [
        ("PASV", "PASV", Transcript.Match.yes),
        ("PASV ", "PASV", .no),
        ("pasv", "PASV", .no),
        ("PASS secret", "PASS *", .yes),
        ("PASS two words", "PASS *", .yes),
        ("PASS ", "PASS *", .no),
        ("PASS", "PASS *", .no),
        ("USER x", "PASS *", .no),
        // The same name in NFC and in NFD: equal as Swift strings, different on the wire.
        ("RETR caf\u{E9}", "RETR caf\u{E9}", .yes),
        ("RETR cafe\u{301}", "RETR caf\u{E9}", .no),
        ("a*b", "a*b", .yes),
        ("axb", "a*b", .no),
        ("PORT 127,0,0,1,4,1", "PORT {client}", .dial(port: 1025)),
        ("PORT 127,0,0,1,255,255", "PORT {client}", .dial(port: 65535)),
        ("EPRT |1|127.0.0.1|50000|", "EPRT {client}", .dial(port: 50000)),
        ("PORT 10,0,0,1,4,1", "PORT {client}", .no),
        ("PORT 127,0,0,2,4,1", "PORT {client}", .no),
        ("EPRT |1|192.0.2.1|50000|", "EPRT {client}", .no),
        ("EPRT |2|::1|50000|", "EPRT {client}", .no),
        ("PORT 127,0,0,1,0,0", "PORT {client}", .no),
        ("EPRT |1|127.0.0.1|0|", "EPRT {client}", .no),
        ("PORT 127,0,0,1,256,1", "PORT {client}", .no),
        ("PORT 127,0,0,1,-1,1", "PORT {client}", .no),
        ("PORT 127,0,0,1,+4,1", "PORT {client}", .no),
        ("PORT 127,0,0,1,4", "PORT {client}", .no),
        ("PORT 127,0,0,1,4,1,", "PORT {client}", .no),
        ("PORT 127,0,0,1,4,1 ", "PORT {client}", .no),
        ("PORT ", "PORT {client}", .no),
        ("EPRT |1|127.0.0.1|65536|", "EPRT {client}", .no),
        ("EPRT |1|127.0.0.1|50000", "EPRT {client}", .no),
        ("EPRT |1|127.0.0.1|x|", "EPRT {client}", .no),
        ("LIST 127,0,0,1,4,1", "PORT {client}", .no),
        ("PORT 127,0,0,1,4,1 now", "PORT {client} now", .no),
    ])
    func match(line: String, pattern: String, expected: Transcript.Match) {
        #expect(Transcript.match(line, pattern: pattern) == expected)
    }

    @Test func fillReplacesBothPlaceholders() {
        #expect(Transcript.fill("227 ({data})", dataPort: 50000) == "227 (127,0,0,1,195,80)")
        #expect(Transcript.fill("229 (|||{dataport}|)", dataPort: 50000) == "229 (|||50000|)")
        #expect(Transcript.fill("{dataport} {data} {dataport}", dataPort: 258) == "258 127,0,0,1,1,2 258")
        #expect(Transcript.fill("{client} plain", dataPort: 1) == "{client} plain")
    }

    @Test func exampleFixtureUsesEveryFeature() throws {
        let transcript = try Transcript(fixture: "ftp/example.transcript")
        #expect(transcript.name == "ftp/example.transcript")

        let actions = transcript.steps.map(\.action)
        #expect(actions.contains { if case .expect = $0 { true } else { false } })
        #expect(actions.contains { if case .send(.control, _) = $0 { true } else { false } })
        #expect(actions.contains { if case .send(.data, _) = $0 { true } else { false } })
        #expect(actions.contains(.close(.data)))
        #expect(actions.last == .abort(.control))
        #expect(transcript.steps.contains { $0.delay > .zero && $0.fragment == 1 })
        #expect(transcript.steps.contains { $0.delay > .zero && $0.fragment == nil })

        #expect(actions.contains(.expect("PASS *")))
        #expect(actions.contains(.expect("PORT {client}")))
        #expect(actions.contains { if case .send(_, let text) = $0 { text.contains("{data}") } else { false } })
        #expect(actions.contains { if case .send(_, let text) = $0 { text.contains("{dataport}") } else { false } })
        #expect(actions.dropLast().last == .expect("QUIT"))
    }
}
