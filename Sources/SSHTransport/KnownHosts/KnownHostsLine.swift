import Foundation
import VFS

/// A key entry of a known-hosts file without a marker: the host field, the key type and the key, then perhaps a
/// comment. Comments, `@cert-authority`, `@revoked` and damaged lines are none.
struct KnownHostsLine: Equatable {
    /// The whole field, which may name several hosts.
    let hostField: String
    /// As the file has it, for example `ssh-ed25519`.
    let keyType: String
    let fingerprint: String

    init?(_ line: Data) {
        let fields = line.split { [0x20, 0x09, 0x0D, 0x0A].contains($0) }.prefix(3).map { Data($0) }
        guard fields.count == 3, fields[0].first != UInt8(ascii: "#"), fields[0].first != UInt8(ascii: "@"),
            let hostField = String(validating: fields[0], as: UTF8.self),
            let keyType = String(validating: fields[1], as: UTF8.self), let length = UInt8(exactly: fields[1].count),
            let key = Data(base64Encoded: fields[2]),
            // A key begins with the name of its type, which ssh checks against the line's.
            key.starts(with: [0, 0, 0, length] + fields[1])
        else { return nil }
        self.hostField = hostField
        self.keyType = keyType
        fingerprint = HostKeyFingerprint.of(key)
    }

    /// The entry without its date.
    var knownHost: KnownHost {
        KnownHost(hostPattern: hostField, keyType: keyType, fingerprint: fingerprint, trustedAt: nil)
    }

    /// The lines of a file, each with its newline, so that they join to the same bytes.
    static func lines(of content: Data) -> [Data] {
        var lines: [Data] = []
        var start = content.startIndex
        while start < content.endIndex {
            let end = content[start...].firstIndex(of: 0x0A).map { $0 + 1 } ?? content.endIndex
            lines.append(content[start..<end])
            start = end
        }
        return lines
    }

    /// Whether `host`, as ssh writes it, is one of the names of the field. A field with a pattern or a hashed name
    /// names no host, so that nothing is removed or replaced that might stand for another one.
    func names(_ host: String) -> Bool {
        guard !hostField.hasPrefix("|"), !hostField.contains(where: { "*?!".contains($0) }) else { return false }
        return hostField.split(separator: ",").contains { $0.lowercased() == host.lowercased() }
    }

    /// Whether the key has the type that ssh's messages call `word`.
    func hasType(_ word: String) -> Bool {
        switch word {
        case "ED25519": keyType == "ssh-ed25519"
        case "RSA": keyType == "ssh-rsa"
        case "ECDSA": keyType.hasPrefix("ecdsa-sha2-")
        case "ED25519-SK": keyType == "sk-ssh-ed25519@openssh.com"
        case "ECDSA-SK": keyType.hasPrefix("sk-ecdsa-sha2-")
        default: false
        }
    }
}
