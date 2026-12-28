import Foundation
import VFS

public enum ConnectionImportError: Error, Equatable, Sendable {
    case tooLarge, notAnExport, newerVersion
}

/// What an import would add, shown before anything is saved.
public struct ConnectionImport: Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case unknownProtocol, malformed
        case invalid(ConnectionField)
    }

    public struct Skipped: Equatable, Sendable {
        public let index: Int
        public let name: String?
        public let reason: Reason
    }

    public static let maximumSize = 1_048_576

    /// The user may remove some before adding; `ConnectionLibrary` validates again when adding.
    public var connections: [ConnectionSpec] = []
    public private(set) var groups: [ConnectionGroup] = []
    public private(set) var skipped: [Skipped] = []

    public init(exportedData: Data) throws {
        guard exportedData.count <= Self.maximumSize else { throw ConnectionImportError.tooLarge }
        let content: LenientContent
        do {
            content = try decodeStoreData(LenientContent.self, from: exportedData)
        } catch StoreFileError.newerVersion {
            throw ConnectionImportError.newerVersion
        } catch {
            throw ConnectionImportError.notAnExport
        }
        groups = content.groups
        for (index, record) in content.records.enumerated() {
            switch record.result {
            case .success(let spec): add(spec, at: index)
            case .failure(let failure):
                skipped.append(Skipped(index: index, name: record.name, reason: failure.reason))
            }
        }
    }

    /// From the engine's `listSSHConfigHosts`: one SFTP connection per alias, all other fields default.
    public init(sshAliases: [String]) {
        for (index, alias) in sshAliases.enumerated() {
            add(ConnectionSpec(protocol: .sftp, host: alias), at: index)
        }
    }

    /// Every accepted connection is validated, gets a new identity and does not sync.
    private mutating func add(_ spec: ConnectionSpec, at index: Int) {
        if let field = spec.invalidFields().first {
            skipped.append(Skipped(index: index, name: spec.name, reason: .invalid(field)))
            return
        }
        var copy = spec.withID(ConnectionID())
        copy.syncWithICloud = false
        connections.append(copy)
    }
}

/// The content of an export, read record by record so that one bad record cannot stop the rest.
private struct LenientContent: Decodable {
    struct Record: Decodable {
        var name: String?
        var result: Result<ConnectionSpec, Failure>

        private enum CodingKeys: String, CodingKey {
            case name, `protocol`
        }

        init(from decoder: any Decoder) {
            let container = try? decoder.container(keyedBy: CodingKeys.self)
            name = try? container?.decode(String.self, forKey: .name)
            if let raw = try? container?.decode(String.self, forKey: .protocol),
                ConnectionProtocol(rawValue: raw) == nil
            {
                result = .failure(Failure(reason: .unknownProtocol))
            } else if let spec = try? ConnectionSpec(from: decoder) {
                result = .success(spec)
            } else {
                result = .failure(Failure(reason: .malformed))
            }
        }
    }

    /// `Reason` is public and not an `Error`.
    struct Failure: Error {
        var reason: ConnectionImport.Reason
    }

    struct Group: Decodable {
        var value: ConnectionGroup?

        init(from decoder: any Decoder) {
            value = try? ConnectionGroup(from: decoder)
        }
    }

    var records: [Record]
    var groups: [ConnectionGroup]

    private enum CodingKeys: String, CodingKey {
        case connections, groups
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        records = try container.decode([Record].self, forKey: .connections)
        let decoded = (try? container.decode([Group].self, forKey: .groups)) ?? []
        groups = decoded.compactMap(\.value).filter(\.name.isDisplayName)
    }
}

extension LibraryContents {
    /// Appends the connections in order. A group is matched by name or created, and a name in use gets the lowest
    /// free number from 2.
    package mutating func add(_ imported: ConnectionImport) {
        var names = Set(connections.map(\.name))
        for var spec in imported.connections {
            if let source = imported.groups.first(where: { $0.id == spec.groupID }) {
                if let existing = groups.first(where: { $0.name == source.name }) {
                    spec.groupID = existing.id
                } else {
                    let group = ConnectionGroup(name: source.name, sortIndex: nextGroupSortIndex)
                    groups.append(group)
                    spec.groupID = group.id
                }
            } else {
                spec.groupID = nil
            }

            var name = spec.name
            var number = 2
            while !names.insert(name).inserted {
                name = "\(spec.name) \(number)"
                number += 1
            }
            spec.name = name
            spec.sortIndex = nextSortIndex(inGroup: spec.groupID)
            connections.append(spec)
        }
    }
}
