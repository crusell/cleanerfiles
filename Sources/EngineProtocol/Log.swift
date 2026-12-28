import Diagnostics
import Foundation

/// A log line of the engine. It crosses XPC as its literal text and its `LogValue`s with their classes,
/// never as rendered text, so that the app renders what each destination needs (security.md section 11.2).
public struct LogLine: Codable, Sendable, Equatable {
    public enum Level: String, Codable, Sendable, Equatable {
        case debug, info, warning, error
    }

    public enum Segment: Codable, Sendable, Equatable {
        case literal(String)
        case value(LogValue)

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

        public static func == (lhs: Segment, rhs: Segment) -> Bool {
            lhs.parts == rhs.parts
        }
    }

    public var date: Date
    public var level: Level
    /// The module name.
    public var source: String
    public var segments: [Segment]

    public init(date: Date, level: Level, source: String, segments: [Segment]) {
        self.date = date
        self.level = level
        self.source = source
        self.segments = segments
    }
}
