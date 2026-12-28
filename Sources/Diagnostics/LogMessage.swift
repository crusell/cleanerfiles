/// The argument of a log call: literal text and `LogValue`s. A `String` is neither, so it does not compile.
public struct LogMessage: ExpressibleByStringInterpolation, Sendable {
    package enum Segment: Sendable {
        case literal(String)
        case value(LogValue)
    }

    package let segments: [Segment]

    public struct StringInterpolation: StringInterpolationProtocol {
        var segments: [Segment] = []

        public init(literalCapacity: Int, interpolationCount: Int) {
            segments.reserveCapacity(2 * interpolationCount + 1)
        }

        public mutating func appendLiteral(_ literal: StaticString) {
            segments.append(.literal(literal.description))
        }

        public mutating func appendInterpolation(_ value: LogValue) {
            segments.append(.value(value))
        }
    }

    public init(stringLiteral value: StaticString) {
        segments = [.literal(value.description)]
    }

    public init(stringInterpolation: StringInterpolation) {
        segments = stringInterpolation.segments
    }
}
