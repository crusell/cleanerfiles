import Foundation

/// The output of the probe: one JSON object per line.
enum Reporter {
    /// Writes past the buffers of the standard library, so that a test sees each line at once.
    static func line(_ kind: String, _ values: [String: Any] = [:]) throws {
        var object = values
        object["kind"] = kind
        var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        data.append(UInt8(ascii: "\n"))
        try FileHandle.standardOutput.write(contentsOf: data)
    }
}
