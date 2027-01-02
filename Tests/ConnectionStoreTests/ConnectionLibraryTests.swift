import ConnectionStore
import Foundation
import TestSupport
import Testing
import VFS

private func location(_ fileSystem: FileSystemID) -> Location {
    Location(fileSystem: fileSystem, path: .root)
}

private func names(_ contents: LibraryContents, in group: UUID? = nil) -> [String] {
    contents.connections(in: group).map(\.name)
}

private func sortedNames(_ groups: [ConnectionGroup]) -> [String] {
    groups.sorted { $0.sortIndex < $1.sortIndex }.map(\.name)
}

private func sortedNames(_ favourites: [FavouriteFolder]) -> [String] {
    favourites.sorted { $0.sortIndex < $1.sortIndex }.map(\.name)
}

private let pin = Data(repeating: 7, count: 32)

@Suite(.tags(.unit, .app))
struct Unit_App_ConnectionStoreLibrary {
    /// What a second library on the same folder reads.
    private func reload(_ folder: Folder) async throws -> LibraryContents {
        try await folder.open().contents
    }

    @Test("Opening an empty folder creates nothing")
    func empty() async throws {
        let folder = Folder()
        defer { folder.remove() }
        #expect(try await reload(folder) == LibraryContents())
        #expect(!FileManager.default.fileExists(atPath: folder.url.path))
    }

    #if canImport(Darwin)
        @Test("The default folder is in Application Support")
        func defaultDirectory() {
            #expect(
                ConnectionLibrary.defaultDirectory.path.hasSuffix(
                    "Application Support/org.crusell.cleanerfiles/Store"))
        }
    #endif

    @Test("Connections round-trip through create, edit, reorder, regroup and delete")
    func connections() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        let group = ConnectionGroup(name: "g")
        try await library.save(group)

        var a = connection("a")
        a.sortIndex = 40
        a.localFolder = "/Users/test/Sites"
        try await library.save(a)
        let b = connection("b")
        try await library.save(b)
        try await library.save(connection("c"))
        var stored = try await reload(folder)
        #expect(await library.contents == stored)
        #expect(names(stored) == ["a", "b", "c"])
        #expect(stored.connections(in: nil).map(\.sortIndex) == [0, 1, 2])
        #expect(stored.connections(in: nil).first?.localFolder == "~/Sites")

        a.name = "a2"
        try await library.save(a)
        #expect(names(try await reload(folder)) == ["a2", "b", "c"])

        try await library.moveConnection(a.id, toGroup: nil, at: 99)
        #expect(names(try await reload(folder)) == ["b", "c", "a2"])
        try await library.moveConnection(a.id, toGroup: nil, at: -1)
        #expect(names(try await reload(folder)) == ["a2", "b", "c"])

        try await library.moveConnection(b.id, toGroup: group.id, at: 5)
        stored = try await reload(folder)
        #expect(names(stored) == ["a2", "c"])
        #expect(names(stored, in: group.id) == ["b"])

        a.groupID = group.id
        try await library.save(a)
        stored = try await reload(folder)
        #expect(names(stored, in: group.id) == ["b", "a2"])
        #expect(stored.connections(in: nil).map(\.sortIndex) == [0])

        try await library.deleteConnection(b.id)
        try await library.deleteConnection(ConnectionID())
        stored = try await reload(folder)
        #expect(await library.contents == stored)
        #expect(names(stored, in: group.id) == ["a2"])
        #expect(names(stored) == ["c"])

        await #expect(throws: VFSError.unsupported(operation: "moveConnection")) {
            try await library.moveConnection(b.id, toGroup: nil, at: 0)
        }
        await #expect(throws: VFSError.unsupported(operation: "duplicate")) {
            try await library.duplicate(b.id)
        }
    }

    @Test("Several connections move in one write, in their order, and what is gone is left out")
    func moveSeveral() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        let group = ConnectionGroup(name: "g")
        try await library.save(group)
        let (a, b) = (connection("a", group: group.id), connection("b", group: group.id))
        let (c, d) = (connection("c"), connection("d"))
        for spec in [a, b, c, d] { try await library.save(spec) }

        // A second write would fail.
        folder.hook.arm { $0 > 1 }
        try await library.moveConnections([d.id, ConnectionID(), c.id], toGroup: group.id, before: b.id)
        #expect(names(try await reload(folder), in: group.id) == ["a", "d", "c", "b"])
        folder.hook.arm { _ in false }
        // Not in the group any more, or never: at the end.
        try await library.moveConnections([a.id], toGroup: group.id, before: ConnectionID())
        try await library.moveConnections([d.id], toGroup: nil, before: b.id)
        let stored = try await reload(folder)
        #expect(names(stored, in: group.id) == ["c", "b", "a"])
        #expect(names(stored) == ["d"])
        #expect(stored.sortedGroups == [group])
    }

    @Test("An SMB connection keeps its share")
    func smb() async throws {
        let folder = Folder()
        defer { folder.remove() }
        var nas = connection("nas")
        nas.becomeSMB()
        try await folder.open().save(nas)
        #expect(try await reload(folder).connections == [nas])
    }

    @Test("Groups round-trip, and deleting one keeps its connections")
    func groups() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        var first = ConnectionGroup(name: "first", sortIndex: 9)
        let second = ConnectionGroup(name: "second")
        try await library.save(first)
        try await library.save(second)
        first.name = "renamed"
        first.sortIndex = 50
        try await library.save(first)
        #expect(sortedNames(try await reload(folder).groups) == ["renamed", "second"])

        try await library.moveGroup(second.id, to: -3)
        #expect(sortedNames(try await reload(folder).groups) == ["second", "renamed"])
        try await library.moveGroup(second.id, to: 9)
        #expect(sortedNames(try await reload(folder).groups) == ["renamed", "second"])

        try await library.save(connection("loose"))
        try await library.save(connection("x", group: first.id))
        try await library.save(connection("y", group: first.id))
        try await library.deleteGroup(first.id)
        try await library.deleteGroup(UUID())
        let stored = try await reload(folder)
        #expect(await library.contents == stored)
        #expect(sortedNames(stored.groups) == ["second"])
        #expect(names(stored) == ["loose", "x", "y"])

        await #expect(throws: VFSError.unsupported(operation: "moveGroup")) {
            try await library.moveGroup(first.id, to: 0)
        }
    }

    @Test("A group name follows the rule for connection names", arguments: ["", " ", "a\nb"])
    func invalidGroupName(name: String) async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        await #expect(throws: VFSError.nameInvalid("name")) {
            try await library.save(ConnectionGroup(name: name))
        }
        #expect(await library.contents == LibraryContents())
    }

    @Test("Adding one import twice, or one with a repeated connection, is refused")
    func importTwice() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        let imported = ConnectionImport(sshAliases: ["a", "b"])
        var repeated = imported
        repeated.connections.append(imported.connections[0])
        await #expect(throws: VFSError.unsupported(operation: "addImport")) { try await library.add(repeated) }
        #expect(await library.contents == LibraryContents())

        try await library.add(imported)
        let contents = await library.contents
        await #expect(throws: VFSError.unsupported(operation: "addImport")) { try await library.add(imported) }
        #expect(await library.contents == contents)
        #expect(names(contents) == ["a", "b"])
    }

    @Test("Favourite folders round-trip, local with bookmark data and on a connection")
    func favourites() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        let server = connection("s")
        try await library.save(server)
        var local = FavouriteFolder(name: "local", location: location(.local), bookmark: Data([1, 2, 3]))
        let remote = FavouriteFolder(name: "remote", location: location(.connection(server.id)))
        try await library.save(local)
        try await library.save(remote)
        local.name = "home"
        local.sortIndex = 30
        try await library.save(local)
        var stored = try await reload(folder)
        #expect(await library.contents == stored)
        #expect(sortedNames(stored.favourites) == ["home", "remote"])
        #expect(stored.favourites.first { $0.id == local.id }?.bookmark == Data([1, 2, 3]))

        try await library.moveFavourite(remote.id, to: 0)
        #expect(sortedNames(try await reload(folder).favourites) == ["remote", "home"])
        try await library.deleteFavourite(remote.id)
        try await library.deleteFavourite(UUID())
        stored = try await reload(folder)
        #expect(sortedNames(stored.favourites) == ["home"])
        #expect(stored.favourites.map(\.sortIndex) == [0])

        await #expect(throws: VFSError.unsupported(operation: "saveFavourite")) {
            try await library.save(FavouriteFolder(name: "n", location: location(.connection(ConnectionID()))))
        }
        await #expect(throws: VFSError.unsupported(operation: "moveFavourite")) {
            try await library.moveFavourite(remote.id, to: 0)
        }
        #expect(await library.contents == stored)
    }

    @Test("A crash before the rename leaves disk, contents and stream unchanged")
    func crash() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        let server = connection("a")
        try await library.save(server)
        try await library.save(FavouriteFolder(name: "f", location: location(.local)))
        try await library.setCertificatePin(pin, for: server.id)
        let contents = await library.contents
        let files = ["connections.json", "favourites.json", "trust.json"]
        let before = files.map(folder.data)
        var stream = await library.changes(bufferingPolicy: .unbounded).makeAsyncIterator()
        #expect(await stream.next() == contents)

        folder.hook.arm { _ in true }
        await #expect(throws: (any Error).self) { try await library.save(connection("b")) }
        await #expect(throws: (any Error).self) { try await library.deleteConnection(server.id) }
        await #expect(throws: (any Error).self) {
            try await library.save(FavouriteFolder(name: "g", location: location(.local)))
        }
        await #expect(throws: (any Error).self) { try await library.setCertificatePin(nil, for: server.id) }
        await #expect(throws: (any Error).self) { try await library.acknowledgeUnencrypted(acceptedFor: server) }
        #expect(files.map(folder.data) == before)
        #expect(await library.contents == contents)
        #expect(await library.certificatePin(for: server.id) == pin)
        #expect(await library.hasAcknowledgedUnencrypted(server) == false)

        folder.hook.arm { _ in false }
        try await library.save(connection("c"))
        #expect(await stream.next() == library.contents)
    }

    @Test("A failed clean-up after a connection delete is not reported", arguments: [false, true])
    func cleanUp(allLaterWritesFail: Bool) async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        let server = connection("a")
        try await library.save(server)
        try await library.save(FavouriteFolder(name: "f", location: location(.connection(server.id))))
        try await library.setCertificatePin(pin, for: server.id)

        folder.hook.arm { allLaterWritesFail ? $0 >= 2 : $0 == 2 }
        try await library.deleteConnection(server.id)

        #expect(await library.contents == LibraryContents())
        #expect(await library.certificatePin(for: server.id) == nil)
        let second = try folder.open()
        #expect(await second.contents == LibraryContents())
        #expect(await second.certificatePin(for: server.id) == nil)
    }

    @Test("Deleting a connection drops a favourite inside an archive on it")
    func archiveFavourite() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        let server = connection("a")
        try await library.save(server)
        let archive = FileSystemID.archive(container: location(.connection(server.id)))
        try await library.save(FavouriteFolder(name: "in archive", location: location(archive)))
        #expect(try await reload(folder).favourites.count == 1)
        try await library.deleteConnection(server.id)
        #expect(try await reload(folder).favourites.isEmpty)
    }

    @Test("Duplicate copies every field but identity, name and sync, directly after the original")
    func duplicate() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        var original = connection("a")
        original.user = "me"
        original.port = 2222
        original.initialPath = "/srv"
        original.isFavourite = true
        original.syncWithICloud = true
        original.localFolder = "~/Sites"
        try await library.save(original)
        try await library.save(connection("b"))
        try await library.setCertificatePin(pin, for: original.id)
        try await library.acknowledgeUnencrypted(acceptedFor: original)

        let copy = try await library.duplicate(original.id)

        var expected = original.withID(copy.id)
        expected.name = "a copy"
        expected.sortIndex = 1
        expected.syncWithICloud = false
        #expect(copy.id != original.id)
        #expect(copy == expected)
        let stored = try await reload(folder)
        #expect(names(stored) == ["a", "a copy", "b"])
        #expect(stored.connections(in: nil)[1] == expected)
        #expect(await library.certificatePin(for: copy.id) == nil)
        #expect(await library.hasAcknowledgedUnencrypted(copy) == false)
    }

    @Test("Each change is published once, a failed change not at all", .timeLimit(.minutes(1)))
    func notifications() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        var stream = await library.changes(bufferingPolicy: .unbounded).makeAsyncIterator()
        var newest = await library.changes().makeAsyncIterator()
        var expected = [LibraryContents()]

        let server = connection("a")
        try await library.save(server)
        expected.append(await library.contents)
        // Neither an unchanged record nor a pin is a change of the contents.
        try await library.save(server)
        try await library.setCertificatePin(pin, for: server.id)
        await #expect(throws: (any Error).self) { try await library.save(connection("bad", host: "-x")) }
        try await library.save(ConnectionGroup(name: "g"))
        expected.append(await library.contents)
        try await library.save(connection("sentinel"))
        expected.append(await library.contents)

        for contents in expected {
            #expect(await stream.next() == contents)
        }
        #expect(await newest.next() == expected.last)
    }

    @Test("An invalid stored record blocks no other change and cannot be saved again")
    func invalidStored() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let group = ConnectionGroup(name: "g")
        let good = connection("good", group: group.id)
        let bad = connection("bad", group: group.id, host: "-oProxyCommand=x")
        var second = bad
        second.sortIndex = 1
        try folder.write(
            "connections.json", encodeStoreData(ConnectionsFile(connections: [good, second], groups: [group])))
        let library = try folder.open()

        var edited = good
        edited.name = "edited"
        try await library.save(edited)
        try await library.save(connection("new"))
        var stored = try await reload(folder)
        #expect(stored.connections.first { $0.id == bad.id } == second)
        #expect(names(stored, in: group.id) == ["edited", "bad"])

        try await library.moveConnection(bad.id, toGroup: group.id, at: 0)
        try await library.deleteGroup(group.id)
        stored = try await reload(folder)
        #expect(names(stored) == ["new", "bad", "edited"])
        let unchanged = try #require(stored.connections.first { $0.id == bad.id })

        await #expect(throws: VFSError.nameInvalid("host")) { try await library.save(unchanged) }
        await #expect(throws: VFSError.nameInvalid("host")) { try await library.duplicate(bad.id) }
        #expect(await library.contents == stored)
        try await library.deleteConnection(bad.id)
        #expect(names(try await reload(folder)) == ["new", "edited"])
    }

    @Test("An edit changes the stored record in its place, and a new group puts it last there")
    func edit() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        let group = ConnectionGroup(name: "g")
        try await library.save(group)
        try await library.save(connection("other", group: group.id))
        let a = connection("a")
        try await library.save(a)
        try await library.save(connection("b"))

        let edited = try await library.edit(a.id) {
            $0.name = "a2"
            $0.localFolder = "/Users/test/Sites"
        }
        var stored = try await reload(folder)
        #expect(names(stored) == ["a2", "b"])
        #expect(edited == stored.connections.first { $0.id == a.id })
        #expect(edited?.localFolder == "~/Sites")

        let moved = try await library.edit(a.id) { $0.groupID = group.id }
        stored = try await reload(folder)
        #expect(names(stored, in: group.id) == ["other", "a2"])
        #expect(names(stored) == ["b"])
        #expect(moved?.sortIndex == 1)
    }

    @Test("An edit of a connection that is gone changes nothing")
    func editGone() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        let gone = connection("gone")
        try await library.save(gone)
        try await library.deleteConnection(gone.id)
        let contents = await library.contents
        #expect(try await library.edit(gone.id) { $0.name = "back" } == nil)
        #expect(await library.contents == contents)
        #expect(try await reload(folder) == contents)
    }

    /// Before M6-T14 the options of S3 and WebDAV were empty, and none were written.
    @Test("S3 and WebDAV records written without options load with the defaults")
    func httpRecordsWithoutOptions() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let (s3, webDAV) = (ConnectionID(), ConnectionID())
        func record(_ id: ConnectionID, _ proto: String) throws -> String {
            let id = String(decoding: try JSONEncoder().encode(id), as: UTF8.self)
            return #"{"id": \#(id), "name": "\#(proto)", "protocol": "\#(proto)", "host": "", "sortIndex": 0}"#
        }
        let content = #"{"connections": [\#(try record(s3, "s3")), \#(try record(webDAV, "webdav"))], "groups": []}"#
        try folder.write("connections.json", Data(#"{"schemaVersion": 1, "content": \#(content)}"#.utf8))
        let connections = try await reload(folder).connections
        #expect(connections.first { $0.id == s3 }?.options == .s3(S3Options()))
        #expect(connections.first { $0.id == webDAV }?.options == .webdav(WebDAVOptions()))
        #expect(connections.allSatisfy { $0.invalidFields().isEmpty })
    }

    @Test("An edit to an invalid value is refused, also one that leaves an invalid record as it is")
    func editInvalid() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let bad = connection("bad", host: "-x")
        var good = connection("good")
        good.sortIndex = 1
        try folder.write("connections.json", encodeStoreData(ConnectionsFile(connections: [bad, good], groups: [])))
        let library = try folder.open()
        let contents = await library.contents
        await #expect(throws: VFSError.nameInvalid("host")) { try await library.edit(good.id) { $0.host = "-x" } }
        await #expect(throws: VFSError.nameInvalid("host")) { try await library.edit(bad.id) { _ in } }
        #expect(await library.contents == contents)
        #expect(try await reload(folder) == contents)
    }

    @Test("A new invalid record is refused and nothing is written")
    func invalidNew() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        await #expect(throws: VFSError.nameInvalid("host")) {
            try await library.save(connection("bad", host: "-x"))
        }
        #expect(await library.contents == LibraryContents())
        #expect(!FileManager.default.fileExists(atPath: folder.url.path))
    }

    @Test("Pins and acknowledgements survive a reload, stay in trust.json and go with their connection")
    func trust() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        let server = connection("a")
        await #expect(throws: VFSError.unsupported(operation: "setCertificatePin")) {
            try await library.setCertificatePin(pin, for: server.id)
        }
        await #expect(throws: VFSError.unsupported(operation: "acknowledgeUnencrypted")) {
            try await library.acknowledgeUnencrypted(acceptedFor: server)
        }
        try await library.save(server)
        let connections = folder.data("connections.json")
        try await library.setCertificatePin(pin, for: server.id)
        try await library.acknowledgeUnencrypted(acceptedFor: server)

        var second = try folder.open()
        #expect(await second.certificatePin(for: server.id) == pin)
        #expect(await second.hasAcknowledgedUnencrypted(server))
        #expect(folder.data("connections.json") == connections)

        try await library.setCertificatePin(nil, for: server.id)
        second = try folder.open()
        #expect(await second.certificatePin(for: server.id) == nil)
        #expect(await second.hasAcknowledgedUnencrypted(server))

        try await library.setCertificatePin(pin, for: server.id)
        try await library.deleteConnection(server.id)
        #expect(await library.certificatePin(for: server.id) == nil)
        #expect(await library.hasAcknowledgedUnencrypted(server) == false)
        let trust = try #require(folder.data("trust.json"))
        #expect(!String(decoding: trust, as: UTF8.self).contains(pin.base64EncodedString()))
        #expect(!String(decoding: trust, as: UTF8.self).contains("acknowledgedUnencrypted"))
    }

    @Test("Another protocol, host or port forgets the pin and the acknowledgement; other edits keep them")
    func trustOfAnotherServer() async throws {
        let edits: [(forgets: Bool, edit: @Sendable (inout ConnectionSpec) -> Void)] = [
            (false, { $0.name = "b" }), (false, { $0.user = "me" }), (true, { $0.host = "h2" }),
            (true, { $0.port = 2222 }),
            (
                true,
                {
                    $0.protocol = .scp
                    $0.options = .scp(SSHOptions())
                }
            ),
        ]
        for (forgets, edit) in edits {
            let folder = Folder()
            defer { folder.remove() }
            let library = try folder.open()
            let server = connection("a")
            try await library.save(server)
            try await library.setCertificatePin(pin, for: server.id)
            try await library.acknowledgeUnencrypted(acceptedFor: server)

            var edited = server
            edit(&edited)
            try await library.save(edited)
            let expectedPin = forgets ? nil : pin
            for reader in [library, try folder.open()] {
                #expect(await reader.certificatePin(for: server.id) == expectedPin)
                // With the values that are saved now, so that only what is stored can say no.
                #expect(await reader.hasAcknowledgedUnencrypted(edited) == !forgets)
            }
        }
    }

    /// A URL with the case of its scheme and host, its default port or the last slash of its path changed is the same
    /// address; any other change is another.
    @Test(
        "Another URL or endpoint forgets the pin and the acknowledgement",
        arguments: [
            (ConnectionProtocol.webdav, "https://dav.example.com/files", "HTTPS://Dav.Example.com:443/files/", false),
            (.webdav, "http://dav.example.com/files", "http://dav.example.com:80/files", false),
            (.webdav, "https://dav.example.com/files", "http://dav.example.com/files", true),
            (.webdav, "https://dav.example.com/files", "https://dav.example.com/other", true),
            (.webdav, "https://dav.example.com/files", "https://dav.example.com:8443/files", true),
            (.s3, "http://127.0.0.1:9001", "HTTP://127.0.0.1:9001/", false),
            (.s3, "http://127.0.0.1:9001", "http://127.0.0.1:9002", true),
            (.s3, "https://s3.example.com", "http://s3.example.com", true),
        ])
    func trustOfAnotherURL(proto: ConnectionProtocol, old: String, new: String, forgets: Bool) async throws {
        func spec(_ url: String) -> ConnectionSpec {
            var spec = ConnectionSpec(name: "a", protocol: proto, host: "")
            if proto == .s3 {
                var s3 = S3Options()
                s3.provider = .generic
                s3.endpoint = url
                spec.options = .s3(s3)
            } else {
                var webDAV = WebDAVOptions()
                webDAV.url = url
                spec.options = .webdav(webDAV)
            }
            return spec
        }
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        let server = spec(old)
        try await library.save(server)
        try await library.setCertificatePin(pin, for: server.id)
        try await library.acknowledgeUnencrypted(acceptedFor: server)
        var edited = spec(new).withID(server.id)
        edited.sortIndex = server.sortIndex
        try await library.save(edited)
        #expect(await library.certificatePin(for: server.id) == (forgets ? nil : pin))
        #expect(await library.hasAcknowledgedUnencrypted(edited) == !forgets)
    }

    @Test("The region of Amazon S3 is part of its address; the bucket is not")
    func amazonAddress() {
        var spec = ConnectionSpec(protocol: .s3, host: "")
        var s3 = S3Options()
        spec.options = .s3(s3)
        var other = spec
        s3.bucket = "photos"
        other.options = .s3(s3)
        #expect(spec.hasAddress(of: other))
        s3.region = "eu-north-1"
        other.options = .s3(s3)
        #expect(!spec.hasAddress(of: other))
    }

    private func ftp() -> ConnectionSpec {
        var spec = ConnectionSpec(name: "a", protocol: .ftp, host: "h")
        spec.port = 21
        return spec
    }

    @Test("An accepted certificate is stored only for the saved server that it was accepted for")
    func storeAcceptedPin() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        let server = ftp()
        try await library.storeCertificatePin(pin, acceptedFor: server)
        #expect(!FileManager.default.fileExists(atPath: folder.url.path), "The connection is not saved")

        try await library.save(server)
        let edits: [@Sendable (inout ConnectionSpec) -> Void] = [
            { $0.host = "old" }, { $0.port = 2121 }, { $0.port = nil }, { $0.protocol = .webdav },
        ]
        for edit in edits {
            var accepted = server
            edit(&accepted)
            try await library.storeCertificatePin(pin, acceptedFor: accepted)
            #expect(await library.certificatePin(for: server.id) == nil)
        }
        #expect(folder.data("trust.json") == nil)

        var renamed = server
        renamed.name = "b"
        renamed.user = "me"
        try await library.storeCertificatePin(pin, acceptedFor: renamed)
        for reader in [library, try folder.open()] {
            #expect(await reader.certificatePin(for: server.id) == pin)
        }
    }

    @Test("An acknowledgement is stored, and counts, only for the saved server that it was given for")
    func storeAcknowledgement() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        let server = ftp()
        try await library.save(server)
        let edits: [@Sendable (inout ConnectionSpec) -> Void] = [
            { $0.host = "old" }, { $0.port = 2121 }, { $0.port = nil }, { $0.protocol = .webdav },
        ]
        let others = edits.map { edit in
            var other = server
            edit(&other)
            return other
        }
        for other in others { try await library.acknowledgeUnencrypted(acceptedFor: other) }
        #expect(await library.hasAcknowledgedUnencrypted(server) == false)
        #expect(folder.data("trust.json") == nil)

        var renamed = server
        renamed.name = "b"
        renamed.user = "me"
        try await library.acknowledgeUnencrypted(acceptedFor: renamed)
        for reader in [library, try folder.open()] {
            #expect(await reader.hasAcknowledgedUnencrypted(server))
            for other in others { #expect(await reader.hasAcknowledgedUnencrypted(other) == false) }
        }
    }

    @Test("A pin that is not a SHA-256 is refused", arguments: [0, 31, 33])
    func pinOfWrongLength(_ count: Int) async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        let server = ftp()
        try await library.save(server)
        try await library.storeCertificatePin(pin, acceptedFor: server)
        await #expect(throws: VFSError.unsupported(operation: "storeCertificatePin")) {
            try await library.storeCertificatePin(Data(repeating: 1, count: count), acceptedFor: server)
        }
        #expect(await library.certificatePin(for: server.id) == pin)
    }

    @Test("Deleting a stale pin leaves a newer one and the acknowledgement")
    func deleteStalePin() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        let server = ftp()
        try await library.deleteCertificatePin(pin, for: server.id)
        try await library.save(server)
        try await library.acknowledgeUnencrypted(acceptedFor: server)
        let newer = Data(repeating: 8, count: 32)
        try await library.storeCertificatePin(newer, acceptedFor: server)

        try await library.deleteCertificatePin(pin, for: server.id)
        #expect(await library.certificatePin(for: server.id) == newer)
        try await library.deleteCertificatePin(newer, for: server.id)
        for reader in [library, try folder.open()] {
            #expect(await reader.certificatePin(for: server.id) == nil)
            #expect(await reader.hasAcknowledgedUnencrypted(server))
        }
    }

    @Test("A new host is not saved while the old trust cannot be removed")
    func trustNotRemoved() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        let server = connection("a")
        try await library.save(server)
        try await library.acknowledgeUnencrypted(acceptedFor: server)
        let contents = await library.contents

        folder.hook.arm { $0 == 1 }
        var edited = server
        edited.host = "h2"
        await #expect(throws: (any Error).self) { try await library.save(edited) }
        #expect(await library.contents == contents)
        #expect(try await reload(folder) == contents)
        #expect(await library.hasAcknowledgedUnencrypted(server))
    }

    @Test(
        "A damaged or newer file makes opening fail and is left as it is",
        arguments: ["connections.json", "favourites.json", "trust.json"],
        ["not JSON", #"{"schemaVersion": 2, "content": []}"#])
    func damaged(name: String, text: String) throws {
        let folder = Folder()
        defer { folder.remove() }
        try folder.write(name, Data(text.utf8))
        #expect(throws: StoreFileError.self) { try folder.open() }
        #expect(folder.data(name) == Data(text.utf8))
    }
}
