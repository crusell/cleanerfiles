#if canImport(os)
    import os
#else
    import Foundation
#endif

/// A line split the way `os.Logger` needs it: privacy options are fixed at compile time, so each
/// privacy class gets its own argument.
package struct OSLogArguments: Sendable {
    /// Literals and public values, with `{1}` to `{3}` for hashed values and `{server}` for server text.
    package private(set) var template = ""
    package private(set) var hashed: [String] = []
    package private(set) var serverText: String?

    package init(_ line: Log.Line) {
        for segment in line.segments {
            switch segment {
            case .literal(let literal):
                template += literal
            case .value(let value):
                switch value.privacy {
                case .public:
                    template += value.text
                case .private:
                    template += "{server}"
                    serverText = serverText.map { "\($0) | \(value.text)" } ?? value.text
                case .hashed where hashed.count < 3:
                    hashed.append(value.text)
                    template += "{\(hashed.count)}"
                case .hashed:
                    template += "<redacted>"
                }
            }
        }
    }
}

extension Log.Line {
    /// The form written to standard error where `os` is not available. No value is in clear except public ones.
    package var standardErrorText: String {
        var text = "\(level.rawValue) \(category.rawValue): "
        for segment in segments {
            switch segment {
            case .literal(let literal):
                text += literal
            case .value(let value):
                switch value.privacy {
                case .public:
                    text += value.text
                case .private:
                    text += "<private>"
                case .hashed:
                    // Seeded per process: enough to match lines within one run.
                    var hasher = Hasher()
                    hasher.combine(value.text)
                    text += "<hash:\(String(UInt(bitPattern: hasher.finalize()), radix: 16))>"
                }
            }
        }
        return text
    }
}

#if canImport(os)
    extension Log {
        static func platformSink(for category: Category) -> @Sendable (Line) -> Void {
            let log = OSLog(subsystem: "org.crusell.cleanerfiles", category: category.rawValue)
            let logger = Logger(log)
            return { line in
                let type: OSLogType =
                    switch line.level {
                    case .debug: .debug
                    case .info: .info
                    case .warning: .default
                    case .error: .error
                    }
                // Debug lines are normally discarded, so do not format them first.
                if log.isEnabled(type: type) { write(line, as: type, to: logger) }
            }
        }

        private static func write(_ line: Line, as type: OSLogType, to logger: Logger) {
            let arguments = OSLogArguments(line)
            let template = arguments.template
            let h = arguments.hashed

            // One call for each shape, because an OSLogMessage cannot be built in a loop.
            switch (h.count, arguments.serverText) {
            case (0, nil):
                logger.log(level: type, "\(template, privacy: .public)")
            case (0, let server?):
                logger.log(level: type, "\(template, privacy: .public) {server}=\(server, privacy: .private)")
            case (1, nil):
                logger.log(level: type, "\(template, privacy: .public) {1}=\(h[0], privacy: .private(mask: .hash))")
            case (1, let server?):
                logger.log(
                    level: type,
                    """
                    \(template, privacy: .public) {1}=\(h[0], privacy: .private(mask: .hash)) \
                    {server}=\(server, privacy: .private)
                    """)
            case (2, nil):
                logger.log(
                    level: type,
                    """
                    \(template, privacy: .public) {1}=\(h[0], privacy: .private(mask: .hash)) \
                    {2}=\(h[1], privacy: .private(mask: .hash))
                    """)
            case (2, let server?):
                logger.log(
                    level: type,
                    """
                    \(template, privacy: .public) {1}=\(h[0], privacy: .private(mask: .hash)) \
                    {2}=\(h[1], privacy: .private(mask: .hash)) {server}=\(server, privacy: .private)
                    """)
            case (_, nil):
                logger.log(
                    level: type,
                    """
                    \(template, privacy: .public) {1}=\(h[0], privacy: .private(mask: .hash)) \
                    {2}=\(h[1], privacy: .private(mask: .hash)) {3}=\(h[2], privacy: .private(mask: .hash))
                    """)
            case (_, let server?):
                logger.log(
                    level: type,
                    """
                    \(template, privacy: .public) {1}=\(h[0], privacy: .private(mask: .hash)) \
                    {2}=\(h[1], privacy: .private(mask: .hash)) {3}=\(h[2], privacy: .private(mask: .hash)) \
                    {server}=\(server, privacy: .private)
                    """)
            }
        }
    }
#else
    extension Log {
        static func platformSink(for _: Category) -> @Sendable (Line) -> Void {
            return { try? FileHandle.standardError.write(contentsOf: Data("\($0.standardErrorText)\n".utf8)) }
        }
    }
#endif
