#if os(macOS)
    import Foundation
    import Testing

    /// Asks the system `ssh` how it reads a generated configuration, with `ssh -G`, which prints the options and
    /// connects to nothing. Everything happens in a temporary directory that is removed afterwards; `ssh` gets a
    /// constructed environment and never runs without `-G`, nor without an `-F` file inside that directory.
    struct SSHGProbe {
        struct Result {
            /// The values per option, with the option name in lower case as `ssh` prints it.
            let options: [String: [String]]
            /// What `ssh` printed.
            let output: String
            /// Every configuration file that `ssh` opened, in order.
            let configurationFiles: [String]
        }

        enum Failure: Error {
            case unsafeArguments([String])
            case failed(status: Int32, standardError: String)
        }

        /// The temporary directory. Usable as a runtime directory.
        let root: String
        /// The temporary home directory. It contains an empty `.ssh` directory.
        let home: String

        static func run(homeName: String = "home", _ body: (SSHGProbe) throws -> Void) throws {
            let name = String(UUID().uuidString.prefix(8))
            let root = URL(filePath: NSTemporaryDirectory()).appending(path: name).path(percentEncoded: false)
            let probe = SSHGProbe(root: root, home: "\(root)/\(homeName)")
            defer { try? FileManager.default.removeItem(atPath: root) }
            try FileManager.default.createDirectory(
                atPath: "\(probe.home)/.ssh", withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try body(probe)
        }

        /// The temporary home's `.ssh/config`. An `Include` in it must name an absolute path, because `ssh` takes a
        /// relative one from the real home directory.
        func writeUserConfig(_ text: String) throws {
            try text.write(toFile: "\(home)/.ssh/config", atomically: true, encoding: .utf8)
        }

        /// Takes a whole argument list that starts with `/usr/bin/ssh`, and adds `-G` itself.
        /// `-v` changes `LogLevel` and nothing else; `withLogLevel` takes the options from a second run without it.
        func read(_ arguments: [String], withLogLevel: Bool = false) throws -> Result {
            guard arguments.first == "/usr/bin/ssh", let flag = arguments.firstIndex(of: "-F"),
                flag + 1 < arguments.count, isUnderRoot(arguments[flag + 1])
            else {
                throw Failure.unsafeArguments(arguments)
            }
            let rest = arguments.dropFirst()
            let (verboseOutput, log) = try launch(["-v", "-G"] + rest)
            let output = withLogLevel ? try launch(["-G"] + rest).output : verboseOutput

            var options: [String: [String]] = [:]
            for line in output.split(separator: "\n") {
                let parts = line.split(separator: " ", maxSplits: 1)
                options[String(parts[0]), default: []].append(parts.count > 1 ? String(parts[1]) : "")
            }
            let marker = "Reading configuration data "
            let files = log.split(whereSeparator: \.isNewline).compactMap { line in
                line.range(of: marker).map { unescaped(line[$0.upperBound...]) }
            }
            #expect(!files.isEmpty, "ssh -v named no configuration file")
            for file in files {
                #expect(isUnderRoot(file) || file.hasPrefix("/etc/ssh/"), "ssh read \(file)")
            }
            return Result(options: options, output: output, configurationFiles: files)
        }

        /// In its log `ssh` writes a backslash as `\\` and a byte outside ASCII as `\ooo`.
        private func unescaped(_ text: Substring) -> String {
            var bytes: [UInt8] = []
            var rest = Array(text.utf8)[...]
            while let byte = rest.popFirst() {
                if byte != UInt8(ascii: "\\") {
                    bytes.append(byte)
                } else if let octal = UInt8(String(decoding: rest.prefix(3), as: UTF8.self), radix: 8) {
                    bytes.append(octal)
                    rest = rest.dropFirst(3)
                } else if let escaped = rest.popFirst() {
                    bytes.append(escaped)
                }
            }
            return String(decoding: bytes, as: UTF8.self)
        }

        private func isUnderRoot(_ path: String) -> Bool {
            // /var is a symbolic link to /private/var.
            func plain(_ path: String) -> String {
                path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path
            }
            return plain(path).hasPrefix(plain(root) + "/") && !path.contains("/../")
        }

        private func launch(_ arguments: [String]) throws -> (output: String, error: String) {
            let process = Process()
            let output = Pipe()
            let error = Pipe()
            process.executableURL = URL(filePath: "/usr/bin/ssh")
            process.arguments = arguments
            process.environment = ["HOME": home, "PATH": "/usr/bin:/bin", "LC_ALL": "C"]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = error
            try process.run()
            // Both outputs are far smaller than a pipe's buffer, so reading them in turn cannot block ssh.
            let outputData = output.fileHandleForReading.readDataToEndOfFile()
            let errorData = error.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let errorText = String(decoding: errorData, as: UTF8.self)
            guard process.terminationStatus == 0 else {
                throw Failure.failed(status: process.terminationStatus, standardError: errorText)
            }
            return (String(decoding: outputData, as: UTF8.self), errorText)
        }
    }
#endif
