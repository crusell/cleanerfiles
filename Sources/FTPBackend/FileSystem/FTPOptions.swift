import Foundation

/// The options of protocols.md section 6.9 that are about files. The others belong to `FTPSession`.
struct FTPOptions: Sendable {
    /// `ftp.encoding`, of the names. Any but `utf8` was chosen by the user, and goes before what the server says: vsftpd
    /// offers UTF8 whatever its names are in. The session must then be made with `asksForUTF8` false.
    enum Encoding: String, CaseIterable, Sendable {
        case utf8, windows1252, cp437, windows1251, shiftJIS, gbk, big5, eucKR
        case latin1 = "iso8859_1"

        var encoding: String.Encoding {
            switch self {
            case .utf8: .utf8
            case .windows1252: .windowsCP1252
            case .latin1: .isoLatin1
            case .windows1251: .windowsCP1251
            case .shiftJIS: .shiftJIS
            // Foundation has no names for these. The numbers are those of Core Foundation with the highest bit set.
            case .cp437: String.Encoding(rawValue: 0x8000_0400)
            // Code page 936. Linux does not know the number of GBK itself.
            case .gbk: String.Encoding(rawValue: 0x8000_0421)
            case .big5: String.Encoding(rawValue: 0x8000_0A03)
            case .eucKR: String.Encoding(rawValue: 0x8000_0940)
            }
        }
    }

    /// `ftp.listCommand`.
    enum ListCommand: String, CaseIterable, Sendable {
        /// `LIST -a`, and `LIST` from then on if the server refuses it.
        case automatic
        case listAll, list
    }

    var encoding = Encoding.utf8
    /// `ftp.serverTimeZone`, of the times of `LIST`.
    var serverTimeZone = TimeZone.gmt
    var listCommand = ListCommand.automatic
}
