import Foundation
import Synchronization

/// The output of the probe: one JSON object per line.
enum Reporter {
    /// Held while a line is written, because the commands of `serve` run at the same time.
    private static let output = Mutex(())

    static func line(_ kind: String, _ values: [String: Any] = [:]) throws {
        var object = values
        object["kind"] = kind
        try write(JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
    }

    static func line(_ value: some Encodable) throws {
        try write(JSONEncoder().encode(value))
    }

    /// Writes past the buffers of the standard library, so that a test sees each line at once.
    private static func write(_ json: Data) throws {
        var line = json
        line.append(UInt8(ascii: "\n"))
        try output.withLock { [line] _ in try FileHandle.standardOutput.write(contentsOf: line) }
    }
}
