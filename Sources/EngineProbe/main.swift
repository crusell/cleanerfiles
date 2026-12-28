import Foundation

// The client of the XPC tests (docs/testing.md section 12). It exists in debug bundles only.
#if DEBUG
    guard let arguments = Arguments(Array(CommandLine.arguments.dropFirst())) else {
        FileHandle.standardError.write(Data(Arguments.usage.utf8))
        exit(2)
    }
    do {
        try await Scenarios.run(arguments)
    } catch {
        try? Reporter.line("error", ["message": String(describing: error)])
        exit(1)
    }
#else
    // The scenarios need the test connection, which exists in debug builds only.
    FileHandle.standardError.write(Data("EngineProbe runs in debug builds only.\n".utf8))
    exit(2)
#endif
