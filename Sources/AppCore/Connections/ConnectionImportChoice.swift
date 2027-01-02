import ConnectionStore
import EngineProtocol
import Foundation
import VFS

/// What an import found, and what of it the user wants (ui.md section 7).
public struct ConnectionImportChoice: Identifiable, Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case tooLarge, notAnExport, newerVersion, unreadable, hostsUnavailable, noHosts
    }

    public let id = UUID()
    /// All at first.
    public var chosen: Set<ConnectionID>
    private let imported: ConnectionImport

    public var found: [ConnectionSpec] { imported.connections }
    public var groups: [ConnectionGroup] { imported.groups }
    public var skipped: [ConnectionImport.Skipped] { imported.skipped }

    package init(_ imported: ConnectionImport) {
        self.imported = imported
        chosen = Set(imported.connections.map(\.id))
    }

    /// The import with the chosen connections only.
    var chosenImport: ConnectionImport {
        var imported = imported
        imported.connections.removeAll { !chosen.contains($0.id) }
        return imported
    }

    /// The file is untrusted. At most one byte more than an export can have is read.
    @concurrent
    public static func read(_ file: URL) async throws(Failure) -> ConnectionImportChoice {
        let data: Data
        do {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            data = try handle.read(upToCount: ConnectionImport.maximumSize + 1) ?? Data()
        } catch {
            throw .unreadable
        }
        do {
            return ConnectionImportChoice(try ConnectionImport(exportedData: data))
        } catch let error as ConnectionImportError {
            switch error {
            case .tooLarge: throw .tooLarge
            case .notAnExport: throw .notAnExport
            case .newerVersion: throw .newerVersion
            }
        } catch {
            throw .notAnExport
        }
    }

    /// The host aliases of `~/.ssh/config`, which only the engine reads.
    public static func sshHosts(from coordinator: PromptCoordinator) async throws(Failure) -> ConnectionImportChoice {
        guard let aliases = await coordinator.sshConfigHosts() else { throw .hostsUnavailable }
        guard !aliases.isEmpty else { throw .noHosts }
        var imported = ConnectionImport(sshAliases: aliases)
        for index in imported.connections.indices {
            imported.connections[index].maxTransferSessions = await coordinator.settings.transferSessions
        }
        return ConnectionImportChoice(imported)
    }
}
