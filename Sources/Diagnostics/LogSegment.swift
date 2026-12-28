/// Codable because the engine sends its log lines to the app with the class of every value (security.md section 11.2).
extension LogMessage.Segment: Codable, Equatable {
    private enum Kind: String, Codable {
        case literal, host, user, path, serverText, `public`
    }

    private enum CodingKeys: String, CodingKey {
        case kind, text
    }

    private var parts: (kind: Kind, text: String) {
        switch self {
        case .literal(let text): (.literal, text)
        case .value(.host(let text)): (.host, text)
        case .value(.user(let text)): (.user, text)
        case .value(.path(let text)): (.path, text)
        case .value(.serverText(let text)): (.serverText, text)
        case .value(.public(let text)): (.public, text)
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let text = try container.decode(String.self, forKey: .text)
        self =
            switch try container.decode(Kind.self, forKey: .kind) {
            case .literal: .literal(text)
            case .host: .value(.host(text))
            case .user: .value(.user(text))
            case .path: .value(.path(text))
            case .serverText: .value(.serverText(text))
            case .public: .value(.public(text))
            }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(parts.kind, forKey: .kind)
        try container.encode(parts.text, forKey: .text)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.parts == rhs.parts
    }
}
