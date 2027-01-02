import Diagnostics
import VFS

extension Reply {
    /// For an error or a prompt.
    var text: String {
        ServerText.cleaned(lines.map { String(decoding: $0, as: UTF8.self) }.joined(separator: " "))
    }

    /// The rows of protocols.md section 6.5 that need no path. `421` never gets here, because it ends the connection.
    func refusal(of command: String) -> VFSError {
        switch code {
        case 500, 501, 502, 504: .unsupported(operation: command)
        case 503: .protocolViolation(detail: "the FTP server refused the order of the commands")
        case 425, 426, 530: .connectionLost
        case 450: .serverBusy()
        case 452: .insufficientSpace
        case 552: .quotaExceeded
        default: asError
        }
    }

    /// The reply as it is.
    var asError: VFSError { .other(domain: "ftp", code: code, message: text) }

    /// vsftpd refuses `EPSV` and `PASV` with `500 OOPS: vsf_sysutil_bind` when every passive port is in use, and ends the
    /// session (protocols.md section 6.5).
    var saysPortsInUse: Bool { code == 500 && text.contains("OOPS: vsf_sysutil_bind") }

    /// Of the greeting, `USER` and `PASS`.
    func loginRefusal(of command: String) -> VFSError {
        switch code {
        case 332, 532: .authenticationFailed(reason: "account required")
        // Not a wrong password: the server would take it once another session has ended.
        case 530 where Self.saysTooManyConnections(text): .serverBusy()
        case 430, 530: .authenticationFailed(reason: text)
        default: refusal(of: command)
        }
    }

    /// In the words of ProFTPD, Pure-FTPd, vsftpd, FileZilla Server and IIS. Failed logins are not meant, which a server
    /// may also call too many.
    private static func saysTooManyConnections(_ text: String) -> Bool {
        let text = text.lowercased()
        return busyPhrases.contains { text.contains($0) }
    }

    private static let busyPhrases =
        ["connections", "users", "clients", "sessions"].flatMap { what in
            [
                "too many \(what)", "too many concurrent \(what)", "too many simultaneous \(what)",
                "maximum number of \(what)", "maximum number of allowed \(what)",
            ]
        } + ["connection limit", "already connected"]

    /// The folder in a `257` reply (RFC 959): in quotation marks, and one inside the name is doubled.
    func quotedPath() -> [UInt8]? {
        let quote = UInt8(ascii: "\"")
        guard let line = lines.first, let open = line.firstIndex(of: quote) else { return nil }
        var path: [UInt8] = []
        var index = open + 1
        while index < line.endIndex {
            if line[index] == quote {
                guard index + 1 < line.endIndex, line[index + 1] == quote else { return path.isEmpty ? nil : path }
                index += 1
            }
            path.append(line[index])
            index += 1
        }
        return nil
    }
}
