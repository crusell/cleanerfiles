#if canImport(Darwin)
    import Darwin
    import Foundation

    /// Adds the values of a benchmark to `.build/perf/<date>-<commit>.json`, with the keys of `Tests/Perf/baseline.json`
    /// (testing.md section 14). One benchmark at a time: two processes would overwrite each other's values.
    public func writePerfResults(_ values: [String: Double], of suite: String) throws {
        let package = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../..").standardizedFileURL
        let folder = package.appending(path: ".build/perf")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let date = Date.now.formatted(.iso8601.year().month().day())
        let file = folder.appending(path: "\(date)-\(try commit(of: package)).json")

        var results: [String: Any] = [:]
        if let data = try? Data(contentsOf: file) {
            results = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        }
        let version = ProcessInfo.processInfo.operatingSystemVersion
        results["machine"] = machineModel()
        results["macOS"] = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        results["date"] = date
        for (key, value) in values {
            results["\(suite).\(key)"] = NSDecimalNumber(string: String(format: "%.2f", value))
        }
        try JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys]).write(to: file)
    }

    private func commit(of package: URL) throws -> String {
        let git = Process()
        git.executableURL = URL(filePath: "/usr/bin/git")
        git.arguments = ["-C", package.path, "rev-parse", "--short", "HEAD"]
        let output = Pipe()
        git.standardOutput = output
        try git.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        git.waitUntilExit()
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func machineModel() -> String {
        var model = [CChar](repeating: 0, count: 64)
        var size = model.count
        sysctlbyname("hw.model", &model, &size, nil, 0)
        return String(decoding: model.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
#endif
