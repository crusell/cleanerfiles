/// The options of protocols.md section 6.9. A missing key takes its default when decoded.
public struct FTPOptions: Hashable, Codable, Sendable {
    public enum Mode: String, Codable, CaseIterable, Sendable { case passive, active }

    /// Of the names. Any but `utf8` was chosen by the user, and goes before what the server says: vsftpd offers UTF8
    /// whatever its names are in.
    public enum Encoding: String, Codable, CaseIterable, Sendable {
        case utf8, windows1252
        case latin1 = "iso8859_1"
        case cp437, windows1251, shiftJIS, gbk, big5, eucKR
    }

    public enum ListCommand: String, Codable, CaseIterable, Sendable {
        /// `LIST -a`, and `LIST` from then on if the server refuses it.
        case automatic
        case listAll, list
    }

    public var anonymous = false
    public var mode = Mode.passive
    public var encoding = Encoding.utf8
    /// A time zone identifier, of the times of LIST.
    public var serverTimeZone = "UTC"
    public var listCommand = ListCommand.automatic
    public var keepAliveDuringTransfers = true

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case anonymous = "ftp.anonymous"
        case mode = "ftp.mode"
        case encoding = "ftp.encoding"
        case serverTimeZone = "ftp.serverTimeZone"
        case listCommand = "ftp.listCommand"
        case keepAliveDuringTransfers = "ftp.keepAliveDuringTransfers"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        anonymous = try container.decodeIfPresent(Bool.self, forKey: .anonymous) ?? anonymous
        mode = try container.decodeIfPresent(Mode.self, forKey: .mode) ?? mode
        encoding = try container.decodeIfPresent(Encoding.self, forKey: .encoding) ?? encoding
        serverTimeZone = try container.decodeIfPresent(String.self, forKey: .serverTimeZone) ?? serverTimeZone
        listCommand = try container.decodeIfPresent(ListCommand.self, forKey: .listCommand) ?? listCommand
        keepAliveDuringTransfers =
            try container.decodeIfPresent(Bool.self, forKey: .keepAliveDuringTransfers) ?? keepAliveDuringTransfers
    }
}
