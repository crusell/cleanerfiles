import AppUI

#if DEBUG
    import Credentials
    import Foundation

    if CommandLine.arguments.dropFirst().first == KeychainCheck.option {
        // Prints the account of its item and keeps the item until its input ends.
        Task {
            do {
                try await KeychainCheck.run { id in
                    try FileHandle.standardOutput.write(contentsOf: Data("\(id)\n".utf8))
                    _ = FileHandle.standardInput.availableData
                }
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("\(error)\n".utf8))
                exit(1)
            }
        }
        dispatchMain()
    }
#endif

CleanerApp.main()
