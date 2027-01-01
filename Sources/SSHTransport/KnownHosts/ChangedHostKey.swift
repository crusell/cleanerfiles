import Foundation
import VFS

/// The name of a host as ssh writes it in known_hosts and in its messages.
struct HostKeyAddress: Sendable, Equatable {
    /// `[127.0.0.1]:2207`, `host.example` or a `HostKeyAlias`.
    let name: String
    let host: String
    /// 22 without brackets.
    let port: UInt16

    /// Also takes the forms of the first-contact question, which have a space and a text in round brackets behind the
    /// name. nil when in doubt.
    init?(_ text: String) {
        var name = Array(text.utf8)[...]
        if let space = name.firstIndex(of: UInt8(ascii: " ")) {
            let address = name[space...].dropFirst()
            guard address.count > 2, address.first == UInt8(ascii: "("), address.last == UInt8(ascii: ")"),
                !address.dropFirst().dropLast().contains(where: { "()".utf8.contains($0) })
            else { return nil }
            name = name[..<space]
        }
        // Visible ASCII, without what known_hosts reads as a list or a pattern, and without the backslash of a byte
        // that ssh has escaped.
        guard !name.isEmpty, name.allSatisfy({ (0x21...0x7E).contains($0) && !#"()*?!,\"#.utf8.contains($0) })
        else { return nil }
        var host = name
        var port = SSHOptions.defaultPort
        if name.first == UInt8(ascii: "[") {
            // ssh writes brackets only for another port than 22.
            guard let end = name.lastIndex(of: UInt8(ascii: "]")),
                name[end...].dropFirst().first == UInt8(ascii: ":"),
                let number = UInt16(sshNumber: name[end...].dropFirst(2)), number != SSHOptions.defaultPort
            else { return nil }
            host = name[..<end].dropFirst()
            port = number
        }
        guard !host.isEmpty, !host.contains(where: { "[]".utf8.contains($0) }) else { return nil }
        self.name = String(decoding: name, as: UTF8.self)
        self.host = String(decoding: host, as: UTF8.self)
        self.port = port
    }
}

/// What ssh says when it refuses a changed key. Only a claim: a server that is already trusted can print such a text,
/// so the caller has to check it.
///
/// The banner of a jump host stands in the same output, byte for byte. It can hold every line of the block but the
/// last, which `ssh` also writes by itself after a first-contact question that was answered with no. So the caller must
/// not read the output of an attempt in which it gave that answer.
struct ChangedHostKey: Sendable, Equatable {
    let address: HostKeyAddress
    /// Of the offered key, such as `ED25519`.
    let keyType: String
    /// Of the offered key: `SHA256:` and 43 characters.
    let fingerprint: String
    /// Of the known key.
    let oldKeyType: String
    /// The file and the line with the known key.
    let file: String
    let line: Int

    /// nil when standard error does not END with exactly one complete block, or names a revoked key.
    init?(standardError: Data) {
        // Anywhere in the output: of two blocks none is taken, and a revoked key is never offered for replacement.
        guard standardError.ranges(of: Data("REMOTE HOST IDENTIFICATION HAS CHANGED".utf8)).count == 1,
            standardError.ranges(of: Data("REVOKED HOST KEY DETECTED".utf8)).isEmpty
        else { return nil }
        var lines = standardError.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
            .map { [UInt8]($0)[...] }
        // The last line has its end too.
        guard lines.popLast()?.isEmpty == true else { return nil }
        let carriageReturn = UInt8(ascii: "\r")
        // A jump host's ssh ends with its own block, and then the outer one says this.
        let proxyEnd = ["Connection closed by UNKNOWN port 65535", "stdio forwarding failed"]
        while let last = lines.last {
            let text = last.last == carriageReturn ? last.dropLast() : last
            guard proxyEnd.contains(where: { text.elementsEqual($0.utf8) }) else { break }
            lines.removeLast()
        }

        // Ubuntu's ssh says before the last two lines how to remove the old key. The command is checked below.
        var removal: ArraySlice<UInt8>?
        if lines.count >= 4, lines[lines.count - 4].elementsEqual("  remove with:\r".utf8) {
            removal = lines[lines.count - 3]
            lines.removeSubrange(lines.count - 4..<lines.count - 2)
        }

        let header = String(repeating: "@", count: 59)
        let length = 13
        guard lines.count >= length else { return nil }
        // ssh ends every line with \r\n. The one before the fingerprint is half of a message, and ends with \n only.
        var block: [ArraySlice<UInt8>] = []
        for (index, line) in lines.suffix(length).enumerated() {
            guard (line.last == carriageReturn) == (index != 6) else { return nil }
            block.append(index == 6 ? line : line.dropLast())
        }
        let fixed = [
            (0, header), (1, "@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @"), (2, header),
            (3, "IT IS POSSIBLE THAT SOMEONE IS DOING SOMETHING NASTY!"),
            (4, "Someone could be eavesdropping on you right now (man-in-the-middle attack)!"),
            (5, "It is also possible that a host key has just been changed."),
            (8, "Please contact your system administrator."), (12, "Host key verification failed."),
        ]
        guard fixed.allSatisfy({ block[$0.0].elementsEqual($0.1.utf8) }) else { return nil }

        /// What stands between the two texts in a line of the block.
        func part(_ index: Int, _ prefix: String, _ suffix: String) -> ArraySlice<UInt8>? {
            let line = block[index]
            guard line.count >= prefix.utf8.count + suffix.utf8.count, line.starts(with: prefix.utf8),
                line.suffix(suffix.utf8.count).elementsEqual(suffix.utf8)
            else { return nil }
            return line.dropFirst(prefix.utf8.count).dropLast(suffix.utf8.count)
        }
        func word(_ bytes: ArraySlice<UInt8>, allowing others: String) -> String? {
            let text = String(decoding: bytes, as: UTF8.self)
            return text[...].isWord(allowing: others) ? text : nil
        }

        // Line 9 names the first known_hosts file, which the caller knows.
        guard let offered = part(6, "The fingerprint for the ", " key sent by the remote host is"),
            let keyType = word(offered, allowing: "-"),
            let digest = part(7, "SHA256:", "."), digest.count == 43, let digest = word(digest, allowing: "+/"),
            part(9, "Add correct host key in ", " to get rid of this message.") != nil,
            let known = part(10, "Offending ", ""), let keyIn = known.firstRange(of: Array(" key in ".utf8)),
            let oldKeyType = word(known[..<keyIn.lowerBound], allowing: "-"),
            // The path may hold colons.
            let colon = known[keyIn.upperBound...].lastIndex(of: UInt8(ascii: ":")),
            let number = Int(sshNumber: known[colon...].dropFirst()),
            let file = Self.path(known[keyIn.upperBound..<colon]),
            let named = part(11, "Host key for ", " has changed and you have requested strict checking.")
        else { return nil }
        if let removal {
            // Both as they are written in the other lines, so nothing is decoded or unquoted.
            let command = [
                Array("  ssh-keygen -f '".utf8), Array(known[keyIn.upperBound..<colon]), Array("' -R '".utf8),
                Array(named), Array("'\r".utf8),
            ]
            guard removal.elementsEqual(command.joined()) else { return nil }
        }
        let name = String(decoding: named, as: UTF8.self)
        // Not the longer forms of the question.
        guard let address = HostKeyAddress(name), address.name == name else { return nil }

        self.address = address
        self.keyType = keyType
        fingerprint = "SHA256:\(digest)"
        self.oldKeyType = oldKeyType
        self.file = file
        line = number
    }

    /// ssh writes a byte from 0x80 up as `\ooo` and a backslash doubled.
    private static func path(_ written: ArraySlice<UInt8>) -> String? {
        let backslash = UInt8(ascii: "\\")
        var bytes: [UInt8] = []
        var rest = written
        while let byte = rest.popFirst() {
            if byte != backslash {
                bytes.append(byte)
            } else if rest.first == backslash {
                bytes.append(rest.removeFirst())
            } else {
                let digits = String(decoding: rest.prefix(3), as: UTF8.self)
                guard digits.utf8.count == 3, let value = UInt8(digits, radix: 8), value >= 0x80 else { return nil }
                bytes.append(value)
                rest = rest.dropFirst(3)
            }
        }
        guard bytes.first == UInt8(ascii: "/") else { return nil }
        return String(bytes: bytes, encoding: .utf8)
    }
}

extension FixedWidthInteger {
    /// A positive number as ssh writes one: digits only, without a leading zero.
    fileprivate init?(sshNumber digits: ArraySlice<UInt8>) {
        guard digits.first != UInt8(ascii: "0"),
            digits.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) })
        else { return nil }
        self.init(String(decoding: digits, as: UTF8.self))
    }
}
