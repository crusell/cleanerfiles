import ConnectionStore
import Credentials
import Diagnostics
import EngineClient
import EngineProtocol
import Foundation
import Security
import TestSupport
import Testing
import VFS

@testable import AppCore

/// A library in a temporary folder, a Keychain in memory and an engine whose answers the test writes.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
final class Unit_App_ConnectionList {
    private let directory = FileManager.default.temporaryDirectory.appending(
        path: "cfm-connections-\(UUID().uuidString)")
    private let engine = JobEngineDouble()
    private let keychain = InMemoryKeychain()
    private let store: CredentialStore
    private let coordinator: PromptCoordinator

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = CredentialStore(keychain: keychain)
        coordinator = PromptCoordinator(
            prompts: PromptQueue(clock: ManualClock()), connections: ConnectionStates(), credentials: store)
        coordinator.send = engine.engine.send
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private func model(_ library: ConnectionLibrary) -> ConnectionListModel {
        ConnectionListModel(library: Task { library }, coordinator: coordinator)
    }

    /// A list over a new library that holds these.
    private func list(
        _ connections: [ConnectionSpec] = [], groups: [ConnectionGroup] = [], in folder: String = "store"
    ) async throws -> ConnectionListModel {
        let library = try ConnectionLibrary(directory: directory.appending(path: folder))
        for group in groups { try await library.save(group) }
        for connection in connections { try await library.save(connection) }
        let list = model(library)
        try await until { list.status == .ready }
        return list
    }

    private func spec(
        _ name: String, host: String = "example.org", user: String? = nil, group: ConnectionGroup? = nil
    ) -> ConnectionSpec {
        var spec = ConnectionSpec(name: name, protocol: .sftp, host: host)
        spec.user = user
        spec.groupID = group?.id
        return spec
    }

    /// The group's name, or "-", and the names of its connections.
    private func shown(_ list: ConnectionListModel) -> [[String]] {
        list.sections.map { [$0.group?.name ?? "-"] + $0.connections.map(\.name) }
    }

    private func write(_ text: String) throws -> URL {
        let file = directory.appending(path: "\(UUID().uuidString).cfmconnections")
        try Data(text.utf8).write(to: file)
        return file
    }

    // MARK: - The list

    @Test func theUngroupedComeFirstThenTheGroupsInTheirOrder() async throws {
        let work = ConnectionGroup(name: "Work")
        let home = ConnectionGroup(name: "Home")
        let empty = ConnectionGroup(name: "Empty")
        let list = try await list(
            [spec("a", group: home), spec("b"), spec("c", group: work), spec("d")], groups: [work, home, empty])

        #expect(shown(list) == [["-", "b", "d"], ["Work", "c"], ["Home", "a"], ["Empty"]])
        #expect(list.sections.map(\.id) == [nil, work.id, home.id, empty.id])
    }

    @Test func theLibraryIsFollowed() async throws {
        let library = try ConnectionLibrary(directory: directory.appending(path: "store"))
        let list = model(library)
        #expect(list.status == .loading)
        try await until { list.status == .ready }

        try await library.save(spec("a"))

        try await until { shown(list) == [["-", "a"]] }
    }

    @Test func theFilterMatchesNameHostAndUser() async throws {
        let group = ConnectionGroup(name: "Work")
        let list = try await list(
            [
                spec("Café"), spec("two", host: "files.example.net"), spec("three", user: "Deploy", group: group),
            ], groups: [group, ConnectionGroup(name: "Empty")])

        list.filter = "CAFE"
        #expect(shown(list) == [["-", "Café"]])
        list.filter = "example.NET"
        #expect(shown(list) == [["-", "two"]])
        list.filter = "deploy"
        #expect(shown(list) == [["Work", "three"]])
        list.filter = "nothing"
        #expect(shown(list) == [])
        list.filter = ""
        #expect(shown(list).count == 3)
    }

    @Test func connectionsAreReorderedAndRegrouped() async throws {
        let work = ConnectionGroup(name: "Work")
        let home = ConnectionGroup(name: "Home")
        let first = spec("a")
        let list = try await list([first, spec("b"), spec("c")], groups: [work, home])

        await list.move([first.id], toGroup: nil, before: nil)
        #expect(shown(list) == [["-", "b", "c", "a"], ["Work"], ["Home"]])
        await list.move([first.id], toGroup: work.id, before: nil)
        #expect(shown(list) == [["-", "b", "c"], ["Work", "a"], ["Home"]])
        await list.moveGroup(home.id, to: 0)
        #expect(shown(list) == [["-", "b", "c"], ["Home"], ["Work", "a"]])
        #expect(list.connection(first.id)?.groupID == work.id)
        #expect(!list.couldNotStore)
    }

    @Test func theStarIsToggledOnTheStoredRecord() async throws {
        let first = spec("a")
        let library = try ConnectionLibrary(directory: directory.appending(path: "store"))
        try await library.save(first)
        let list = model(library)
        try await until { list.status == .ready }
        // An edit that the list has not seen yet.
        var edited = first
        edited.name = "edited"
        try await library.save(edited)

        await list.toggleFavourite(first.id)

        #expect(list.connection(first.id)?.isFavourite == true)
        #expect(list.connection(first.id)?.name == "edited")
        await list.toggleFavourite(first.id)
        #expect(list.connection(first.id)?.isFavourite == false)
    }

    @Test func groupsAreAddedRenamedAndDeleted() async throws {
        let list = try await list([spec("a")])

        let id = try #require(await list.addGroup(named: "Work"))
        await list.move([list.contents.connections[0].id], toGroup: id, before: nil)
        await list.renameGroup(id, to: "Office")
        #expect(shown(list) == [["Office", "a"]])

        await list.deleteGroup(id)
        #expect(shown(list) == [["-", "a"]])
        // A group that is gone does not come back.
        await list.renameGroup(id, to: "Work")
        #expect(list.contents.groups == [])
    }

    @Test func aNameThatCannotBeStoredIsReportedAndChangesNothing() async throws {
        let list = try await list([spec("a")])

        #expect(await list.addGroup(named: "") == nil)

        #expect(list.couldNotStore)
        #expect(list.contents.groups == [])
        list.dismissProblem()
        #expect(!list.couldNotStore)
    }

    @Test func aFailedWriteLeavesTheListAsStored() async throws {
        let first = spec("a")
        let list = try await list([first])
        let file = directory.appending(path: "store")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path) }
        try await store.save(Secret(bytes: "made-up".utf8), for: reference(first), name: first.name)
        _ = keychain.takeCalls()

        await list.delete([first.id])

        #expect(list.couldNotStore)
        #expect(shown(list) == [["-", "a"]])
        #expect(keychain.calls.isEmpty)
    }

    // MARK: - Duplicate and delete

    private func reference(_ spec: ConnectionSpec) throws -> CredentialReference {
        try #require(
            spec.credentialReference(
                for: CredentialRequest(kind: .password, fileSystem: .connection(spec.id), prompt: "")))
    }

    @Test func duplicateMakesAnotherConnectionWithoutTheSecret() async throws {
        let first = spec("a", user: "demo")
        let list = try await list([first, spec("b")])
        try await store.save(Secret(bytes: "made-up".utf8), for: reference(first), name: first.name)
        _ = keychain.takeCalls()

        let id = try #require(await list.duplicate(first.id))

        #expect(id != first.id)
        #expect(list.selection == [id])
        #expect(shown(list) == [["-", "a", "a copy", "b"]])
        #expect(list.connection(id)?.user == "demo")
        #expect(keychain.calls.isEmpty)
        #expect(keychain.items.count == 1)
    }

    @Test func deleteRemovesOnlyTheItemOfThatConnection() async throws {
        let first = spec("a", user: "demo")
        let second = spec("b", user: "demo")
        let list = try await list([first, second])
        for connection in [first, second] {
            try await store.save(Secret(bytes: "made-up".utf8), for: reference(connection), name: connection.name)
        }
        list.selection = [first.id, second.id]
        _ = keychain.takeCalls()

        await list.delete([first.id])

        #expect(shown(list) == [["-", "b"]])
        #expect(list.selection == [second.id])
        #expect(keychain.items.map { $0[kSecAttrAccount as String] as? String } == [second.id.uuidString])
        let asked = keychain.calls.map { $0.dictionary[kSecAttrAccount as String] as? String }
        #expect(asked.allSatisfy { $0 == first.id.uuidString })
        #expect(engine.requests.isEmpty)
    }

    @Test func aKeychainThatFailsDoesNotStopADeletion() async throws {
        let first = spec("a")
        let list = try await list([first])
        keychain.setFixedStatus(errSecMissingEntitlement)

        await list.delete([first.id])

        #expect(shown(list) == [])
        #expect(!list.couldNotStore)
    }

    // MARK: - Export and import

    @Test func anExportedAndDeletedConnectionIsImportedWithoutItsPassword() async throws {
        var first = spec("a", user: "demo")
        first.port = 2222
        first.isFavourite = true
        let group = ConnectionGroup(name: "Work")
        first.groupID = group.id
        let list = try await list([first], groups: [group])
        try await store.save(Secret(bytes: "planted-marker".utf8), for: reference(first), name: first.name)
        _ = keychain.takeCalls()

        let data = try await list.exportData(of: nil)
        #expect(keychain.calls.isEmpty)
        #expect(!String(decoding: data, as: UTF8.self).contains("planted-marker"))
        await list.delete([first.id])
        await list.deleteGroup(group.id)
        _ = keychain.takeCalls()
        let choice = try await ConnectionImportChoice.read(write(String(decoding: data, as: UTF8.self)))
        #expect(await list.add(choice))

        #expect(shown(list) == [["Work", "a"]])
        let restored = try #require(list.contents.connections.first)
        #expect(restored.id != first.id)
        #expect(list.selection == [restored.id])
        #expect(restored.withID(first.id).forEngine == first.forEngine)
        #expect(restored.isFavourite)
        #expect(keychain.calls.isEmpty)
        #expect(keychain.items.isEmpty)
    }

    @Test func exportTakesOnlyTheGivenConnections() async throws {
        let first = spec("a")
        let list = try await list([first, spec("b")])

        let choice = try await ConnectionImportChoice.read(
            write(String(decoding: await list.exportData(of: [first.id]), as: UTF8.self)))

        #expect(choice.found.map(\.name) == ["a"])
    }

    @Test func badRecordsAreSkippedAndReported() async throws {
        func record(_ name: String, _ protocolName: String = "sftp", host: String = "example.org") -> String {
            #"{"id":"\#(UUID().uuidString)","name":"\#(name)","protocol":"\#(protocolName)","host":"\#(host)"}"#
        }
        let records = [
            record("good"), record("new", "gopher"), #"{"name":"half"}"#, record("spaced", host: "not a host"),
        ]
        let choice = try await ConnectionImportChoice.read(
            write(#"{"schemaVersion":1,"content":{"connections":[\#(records.joined(separator: ","))]}}"#))

        #expect(choice.found.map(\.name) == ["good"])
        #expect(choice.chosen == Set(choice.found.map(\.id)))
        #expect(choice.skipped.map(\.name) == ["new", "half", "spaced"])
        #expect(choice.skipped.map(\.reason) == [.unknownProtocol, .malformed, .invalid(.host)])
    }

    @Test func aFileThatIsTooLargeOrNoExportIsRefused() async throws {
        func failure(_ file: URL) async -> ConnectionImportChoice.Failure? {
            do throws(ConnectionImportChoice.Failure) {
                _ = try await ConnectionImportChoice.read(file)
                return nil
            } catch {
                return error
            }
        }
        let large = try write(String(repeating: " ", count: ConnectionImport.maximumSize + 1))
        #expect(await failure(large) == .tooLarge)
        #expect(await failure(try write("not JSON")) == .notAnExport)
        #expect(await failure(try write("")) == .notAnExport)
        #expect(await failure(try write(#"{"schemaVersion":99,"content":{}}"#)) == .newerVersion)
        #expect(await failure(directory.appending(path: "missing")) == .unreadable)
    }

    @Test func onlyTheChosenConnectionsAreAdded() async throws {
        let list = try await list()
        var choice = ConnectionImportChoice(ConnectionImport(sshAliases: ["one", "two"]))
        choice.chosen.remove(choice.found[0].id)

        #expect(await list.add(choice))

        #expect(shown(list) == [["-", "two"]])
        #expect(list.selection == [choice.found[1].id])
        // A second time the identities would be shared.
        #expect(!(await list.add(choice)))
        #expect(list.couldNotStore)
    }

    @Test func theHostsOfTheSSHConfigurationComeFromTheEngine() async throws {
        let asked = Task { [coordinator] in try await ConnectionImportChoice.sshHosts(from: coordinator) }
        try await engine.next(.listSSHConfigHosts).reply(.sshConfigHosts(["alpha", "beta"]))
        let choice = try await asked.value

        #expect(choice.found.map(\.host) == ["alpha", "beta"])
        #expect(choice.found.map(\.protocol) == [.sftp, .sftp])
    }

    @Test func anEngineThatCannotListHostsSaysSo() async throws {
        let asked = Task { [coordinator] () -> ConnectionImportChoice.Failure? in
            do throws(ConnectionImportChoice.Failure) {
                _ = try await ConnectionImportChoice.sshHosts(from: coordinator)
                return nil
            } catch {
                return error
            }
        }
        try await engine.next(.listSSHConfigHosts).fail(.unsupported(operation: "listSSHConfigHosts"))

        #expect(await asked.value == .hostsUnavailable)
    }

    @Test func anEmptySSHConfigurationSaysThatThereAreNone() async throws {
        let asked = Task { [coordinator] () -> ConnectionImportChoice.Failure? in
            do throws(ConnectionImportChoice.Failure) {
                _ = try await ConnectionImportChoice.sshHosts(from: coordinator)
                return nil
            } catch {
                return error
            }
        }
        try await engine.next(.listSSHConfigHosts).reply(.sshConfigHosts([]))

        #expect(await asked.value == .noHosts)
    }

    // MARK: - A library that cannot be read

    @Test func anUnreadableLibraryIsSaidAndLeftAlone() async throws {
        let file = directory.appending(path: "connections.json")
        try Data("damaged".utf8).write(to: file)
        let list = ConnectionListModel(
            library: Task { [directory] in try? ConnectionLibrary(directory: directory) }, coordinator: coordinator)
        try await until { list.status == .unreadable }

        #expect(await list.addGroup(named: "Work") == nil)
        #expect(!(await list.add(ConnectionImportChoice(ConnectionImport(sshAliases: ["one"])))))
        await #expect(throws: (any Error).self) { try await list.exportData(of: nil) }
        #expect(list.couldNotStore)
        #expect(list.sections == [])
        #expect(try Data(contentsOf: file) == Data("damaged".utf8))
    }
}
