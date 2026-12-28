import Foundation

/// The files under `Sources/TestSupport/Fixtures/`.
public enum Fixtures {
    private struct Missing: Error {
        let path: String
    }

    public static func url(_ relativePath: String) throws -> URL {
        guard
            let url = Bundle.module.url(forResource: "Fixtures", withExtension: nil)?.appending(path: relativePath),
            FileManager.default.fileExists(atPath: url.path)
        else { throw Missing(path: relativePath) }
        return url
    }

    public static func data(_ relativePath: String) throws -> Data {
        try Data(contentsOf: url(relativePath))
    }
}
