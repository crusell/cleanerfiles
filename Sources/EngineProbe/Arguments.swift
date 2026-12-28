import Foundation

/// The command line: `<scenario> [--option value]...`.
struct Arguments {
    enum Scenario {
        case hello
        case uncheckedHello
        case sessions(count: Int, hold: Double)
        case list(files: Int)
        case local(path: String)
    }

    static let usage = """
        usage: EngineProbe <scenario> [--support <dir>] [--cache <dir>]
          hello | unchecked-hello
          sessions [--count <n, at least 2>] [--hold <seconds>]
          list [--files <n, 1 to 1000000>]
          local --path <dir>

        """

    var scenario: Scenario
    var support: String
    var cache: String

    /// nil for a wrong command line.
    init?(_ words: [String]) {
        guard let name = words.first, words.count % 2 == 1 else { return nil }
        var options: [String: String] = [:]
        for index in stride(from: 1, to: words.count, by: 2) {
            let option = words[index]
            guard option.hasPrefix("--"), options.updateValue(words[index + 1], forKey: option) == nil else {
                return nil
            }
        }

        func directory(_ option: String, _ folder: String) -> String {
            options.removeValue(forKey: option)
                ?? URL.temporaryDirectory.appending(path: "EngineProbe/\(folder)").path(percentEncoded: false)
        }
        support = directory("--support", "support")
        cache = directory("--cache", "cache")

        switch name {
        case "hello": scenario = .hello
        case "unchecked-hello": scenario = .uncheckedHello
        case "sessions":
            guard let count = Int(options.removeValue(forKey: "--count") ?? "4"), count >= 2,
                let hold = Double(options.removeValue(forKey: "--hold") ?? "6"), (0...3600).contains(hold)
            else { return nil }
            scenario = .sessions(count: count, hold: hold)
        case "list":
            guard let files = Int(options.removeValue(forKey: "--files") ?? "2500"), (1...1_000_000).contains(files)
            else { return nil }
            scenario = .list(files: files)
        case "local":
            guard let path = options.removeValue(forKey: "--path"), !path.isEmpty else { return nil }
            scenario = .local(path: path)
        default: return nil
        }
        // What is left does not belong to the scenario.
        guard options.isEmpty else { return nil }
    }
}
