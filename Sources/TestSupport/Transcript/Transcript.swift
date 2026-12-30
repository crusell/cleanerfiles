import Foundation

/// A scripted dialogue, read from a text file. `ftp/example.transcript` and `http/example.transcript` in
/// Fixtures/transcripts document the format.
package struct Transcript: Sendable, Equatable {
    package enum Channel: Sendable, Equatable { case control, data }

    package enum Action: Sendable, Equatable {
        case expect(String)  // C:
        case send(Channel, String)  // S: or D:, text without line end, placeholders not yet filled
        case close(Channel)  // S: close, D: close
        case abort(Channel)  // S: abort, D: abort
        case receive(Int)  // R: n, that many bytes from the data connection
        case receiveEnd  // R: end
    }

    package struct Step: Sendable, Equatable {
        package let line: Int  // 1-based line in the file
        package let action: Action
        package let delay: Duration  // waited before every piece; .zero without the option
        package let fragment: Int?  // bytes per piece; nil sends the line in one piece. R takes at most 64 KiB

        fileprivate var usesData: Bool {
            switch action {
            case .expect: false
            case .send(let channel, _), .close(let channel), .abort(let channel): channel == .data
            case .receive, .receiveEnd: true
            }
        }
    }

    package struct ParseError: Error, Equatable {
        package let transcript: String
        package let line: Int
        package let reason: String
    }

    package enum Match: Sendable, Equatable {
        case no, yes
        case dial(port: UInt16)
    }

    package let name: String  // for example "ftp/example.transcript", used in failure messages
    package let steps: [Step]  // never empty

    /// With `isHTTP`, steps may follow the end of a connection, because a client opens another.
    package init(name: String, text: String, isHTTP: Bool = false) throws {
        var steps: [Step] = []
        var controlHasEnded = false
        // Split by scalar: "\r\n" is one `Character` and would hide the line end.
        let lines = text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, scalars) in lines.enumerated() {
            let line = Substring(scalars)
            if line.allSatisfy(\.isWhitespace) || line.unicodeScalars.first == "#" { continue }
            do throws(Invalid) {
                let step = try Self.step(line.unicodeScalars, number: index + 1)
                if controlHasEnded, !isHTTP, !step.usesData {
                    throw Invalid(reason: "the control connection has ended")
                }
                if step.action == .close(.control) || step.action == .abort(.control) { controlHasEnded = true }
                steps.append(step)
            } catch {
                throw ParseError(transcript: name, line: index + 1, reason: error.reason)
            }
        }
        guard !steps.isEmpty else { throw ParseError(transcript: name, line: 0, reason: "no steps") }
        self.name = name
        self.steps = steps
    }

    /// Reads `Fixtures/transcripts/<path>`.
    package init(fixture path: String, isHTTP: Bool = false) throws {
        let data = try Fixtures.data("transcripts/" + path)
        try self.init(name: path, text: String(decoding: data, as: UTF8.self), isHTTP: isHTTP)
    }

    /// Compares a client line with the text of a `C:` step. `*` and `{client}` are special only at the end.
    package static func match(_ line: String, pattern: String) -> Match {
        // By bytes: `==` on strings would accept a name in NFD where the script has NFC.
        if line.utf8.elementsEqual(pattern.utf8) { return .yes }
        if pattern.hasSuffix("*") {
            guard let argument = rest(of: line, after: pattern.dropLast()) else { return .no }
            return argument.isEmpty ? .no : .yes
        }
        if pattern.hasSuffix("{client}") {
            guard let argument = rest(of: line, after: pattern.dropLast("{client}".count)),
                let port = loopbackPort(argument)
            else { return .no }
            return .dial(port: port)
        }
        return .no
    }

    /// Replaces `{data}`, `{p1,p2}` and `{dataport}` with the address or the port of the data listener.
    package static func fill(_ text: String, dataPort: UInt16) -> String {
        text.replacing("{data}", with: "127,0,0,1,{p1,p2}")
            .replacing("{p1,p2}", with: "\(dataPort / 256),\(dataPort % 256)")
            .replacing("{dataport}", with: "\(dataPort)")
    }

    // MARK: - Parsing

    private struct Invalid: Error {
        let reason: String
    }

    private static func step(_ line: Substring.UnicodeScalarView, number: Int) throws(Invalid) -> Step {
        let side = line.first
        guard side == "C" || side == "S" || side == "D" || side == "R" else { throw Invalid(reason: "unknown prefix") }
        var rest = line.dropFirst()
        var delay = Duration.zero
        var fragment: Int?

        if rest.first == "[" {
            guard side != "C" else { throw Invalid(reason: "options on C") }
            guard let end = rest.firstIndex(of: "]") else { throw Invalid(reason: "unterminated options") }
            for option in rest[..<end].dropFirst().split(separator: ",", omittingEmptySubsequences: false) {
                let parts = option.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let key = String(Substring(parts[0]))
                let value = parts.count == 2 ? decimal(Substring(parts[1])) : nil
                switch (key, value) {
                case ("delay", let value?): delay = .milliseconds(value)
                case ("fragment", let value?) where value >= 1: fragment = value
                default: throw Invalid(reason: "unknown option or bad number")
                }
            }
            rest = rest[end...].dropFirst()
        }

        guard rest.first == ":" else { throw Invalid(reason: "unknown prefix") }
        rest = rest.dropFirst()
        if rest.first == " " { rest = rest.dropFirst() }
        let text = String(Substring(rest))

        let action: Action
        if side == "C" {
            action = .expect(text)
        } else if side == "R" {
            if text == "end" {
                guard fragment == nil else { throw Invalid(reason: "fragment on R: end") }
                action = .receiveEnd
            } else {
                guard let count = decimal(Substring(text)) else { throw Invalid(reason: "neither a count nor end") }
                action = .receive(count)
            }
        } else {
            let channel: Channel = side == "S" ? .control : .data
            switch text {
            case "close": action = .close(channel)
            case "abort": action = .abort(channel)
            default: action = .send(channel, text)
            }
            if fragment != nil, action != .send(channel, text) {
                throw Invalid(reason: "fragment on close or abort")
            }
        }
        return Step(line: number, action: action, delay: delay, fragment: fragment)
    }

    /// A number written as ASCII digits only: no sign, no space.
    private static func decimal(_ text: Substring) -> Int? {
        text.utf8.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) } ? Int(text) : nil
    }

    // MARK: - Matching

    private static func rest(of line: String, after prefix: Substring) -> Substring? {
        guard line.utf8.starts(with: prefix.utf8) else { return nil }
        return Substring(line.utf8.dropFirst(prefix.utf8.count))
    }

    /// The port of a PORT or EPRT argument that names 127.0.0.1. The server must never dial anything else.
    private static func loopbackPort(_ argument: Substring) -> UInt16? {
        let eprt = argument.split(separator: "|", omittingEmptySubsequences: false)
        if eprt.count == 5 {
            guard eprt[0].isEmpty, eprt[1] == "1", eprt[2] == "127.0.0.1", eprt[4].isEmpty,
                let port = decimal(eprt[3]).flatMap(UInt16.init(exactly:)), port != 0
            else { return nil }
            return port
        }
        let fields = argument.split(separator: ",", omittingEmptySubsequences: false)
        let bytes = fields.compactMap { decimal($0).flatMap(UInt8.init(exactly:)) }
        guard fields.count == 6, bytes.count == 6, bytes.starts(with: [127, 0, 0, 1]) else { return nil }
        let port = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
        return port == 0 ? nil : port
    }
}
