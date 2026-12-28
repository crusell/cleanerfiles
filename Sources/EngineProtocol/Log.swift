import Diagnostics
import Foundation

/// A log line of the engine. It crosses XPC as its literal text and its `LogValue`s with their classes,
/// never as rendered text, so that the app renders what each destination needs (security.md section 11.2).
public struct LogLine: Codable, Sendable, Equatable {
    public var date: Date
    public var level: Log.Level
    public var category: Log.Category
    public var segments: [LogMessage.Segment]

    public init(date: Date, level: Log.Level, category: Log.Category, segments: [LogMessage.Segment]) {
        self.date = date
        self.level = level
        self.category = category
        self.segments = segments
    }
}
