import Foundation
import TestSupport
import Testing
import VFS

/// Both coders, with the value inside an array: PropertyListEncoder cannot encode a top-level string or number.
func roundTrips<Value: Codable>(_ value: Value) throws -> [Value] {
    let json = try JSONDecoder().decode([Value].self, from: JSONEncoder().encode([value]))
    let plist = try PropertyListDecoder().decode([Value].self, from: PropertyListEncoder().encode([value]))
    #expect(json.count == 1 && plist.count == 1)
    return json + plist
}

private let longName = FileName(raw: Data(String(repeating: "n", count: 100).utf8))
private let brokenName = FileName(raw: Data([0x61, 0xFF, 0xFE, 0x62]))
private let otherEncodingName = FileName(raw: Data([0xE9]), display: "é")

private func path() throws -> VFSPath {
    try VFSPath(components: [longName, brokenName, otherEncodingName])
}

private let stamp = Timestamp(seconds: -5, nanoseconds: 999_999_999, precision: .nanosecond, zoneKnown: true)
private let coarseStamp = Timestamp(seconds: 1_800_000_000, nanoseconds: 0, precision: .minute, zoneKnown: false)

/// Stands in for a VFSPath on the other side of a process boundary that did not check its components.
private struct UncheckedPath: Codable {
    let components: [FileName]
}

private let badComponents: [Data] = [
    Data(), Data(".".utf8), Data("..".utf8), Data("a/b".utf8), Data("/".utf8), Data([0x61, 0x00]),
]

@Suite(.tags(.unit, .vfs))
struct Unit_VFS_Types {
    @Test func fileNameDecodesUndecodableBytesAsReplacementCharacters() {
        #expect(brokenName.display == "a\u{FFFD}\u{FFFD}b")
        #expect(brokenName.raw == Data([0x61, 0xFF, 0xFE, 0x62]))
        #expect(longName.raw.count == 100)
        #expect(longName.display == String(repeating: "n", count: 100))
        #expect(otherEncodingName.display == "é")
    }

    @Test func namesCompareByRawBytes() {
        let a = FileName(raw: Data("a".utf8), display: "one")
        let b = FileName(raw: Data("a".utf8), display: "two")
        let c = FileName(raw: Data("c".utf8), display: "one")
        #expect(a == b)
        #expect(a.hashValue == b.hashValue)
        #expect(a != c)
        #expect(Set([a, b, c]).count == 2)
    }

    @Test(arguments: badComponents)
    func pathRejectsComponent(raw: Data) {
        let name = FileName(raw: raw, display: "shown")
        #expect(throws: VFSError.nameInvalid("shown")) { try VFSPath(components: [longName, name]) }
    }

    @Test(arguments: badComponents)
    func pathRejectsComponentWhenDecoding(raw: Data) throws {
        let unchecked = [UncheckedPath(components: [FileName(raw: raw, display: "ok")])]
        let json = try JSONEncoder().encode(unchecked)
        let plist = try PropertyListEncoder().encode(unchecked)
        #expect(throws: VFSError.self) { try JSONDecoder().decode([VFSPath].self, from: json) }
        #expect(throws: VFSError.self) { try PropertyListDecoder().decode([VFSPath].self, from: plist) }
    }

    @Test func pathChecksRawNotDisplay() throws {
        let name = FileName(raw: Data("fine".utf8), display: "..")
        #expect(try VFSPath(components: [name]).components.count == 1)
        #expect(VFSPath.root.components.isEmpty)
    }

    @Test func identityTypesRoundTrip() throws {
        for name in [longName, brokenName, otherEncodingName] {
            for decoded in try roundTrips(name) {
                #expect(decoded == name)
                #expect(decoded.display == name.display)
            }
        }
        for value in [VFSPath.root, try path()] {
            for decoded in try roundTrips(value) {
                #expect(decoded == value)
                #expect(decoded.components.map(\.display) == value.components.map(\.display))
            }
        }
        let location = Location(fileSystem: .connection(ConnectionID()), path: try path())
        let archive = FileSystemID.archive(container: location)
        let nested = Location(fileSystem: archive, path: try path())
        for id in [.local, location.fileSystem, archive, .archive(container: nested)] as [FileSystemID] {
            for decoded in try roundTrips(id) {
                #expect(decoded == id)
            }
        }
        for decoded in try roundTrips(nested) {
            #expect(decoded == nested)
        }
    }

    @Test func anArchiveNeedsTheConnectionOfItsFile() throws {
        let id = ConnectionID()
        for (outermost, connection) in [(FileSystemID.connection(id), id), (.local, nil)] {
            let archive = FileSystemID.archive(container: Location(fileSystem: outermost, path: try path()))
            let nested = FileSystemID.archive(container: Location(fileSystem: archive, path: try path()))
            #expect([outermost, archive, nested].map(\.connectionID) == [connection, connection, connection])
        }
    }

    @Test func valueTypesRoundTrip() throws {
        for value in [stamp, coarseStamp] {
            #expect(try roundTrips(value) == [value, value])
        }
        for precision in [Timestamp.Precision.nanosecond, .second, .minute, .day] {
            #expect(try roundTrips(precision) == [precision, precision])
        }
        for value in [
            POSIXPermissions(mode: 0o4755, owner: "root", group: "wheel"), POSIXPermissions(mode: 0),
        ] {
            #expect(try roundTrips(value) == [value, value])
        }
        for algorithm in [ChecksumAlgorithm.crc32, .crc32c, .md5, .sha1, .sha256] {
            #expect(try roundTrips(algorithm) == [algorithm, algorithm])
        }
        for kind in [Entry.Kind.file, .directory, .symlink, .other] {
            #expect(try roundTrips(kind) == [kind, kind])
        }
    }

    @Test func entryRoundTrips() throws {
        let full = Entry(
            name: brokenName, kind: .symlink, size: .max, modified: stamp, created: coarseStamp,
            permissions: POSIXPermissions(mode: 0o644, owner: "501", group: "staff"), symlinkTarget: "../x",
            isHidden: true, backendSpecific: ["ETag": "abc"])
        let empty = Entry(name: longName, kind: .directory, isHidden: false, backendSpecific: [:])
        #expect(full.id.raw == brokenName.raw)
        for entry in [full, empty] {
            for decoded in try roundTrips(entry) {
                #expect(decoded == entry)
            }
        }
    }

    @Test func capabilitiesRoundTrip() throws {
        // Two complementary values, so that a field decoded from the wrong key shows.
        for flag in [true, false] {
            let value = Capabilities(
                caseSensitive: flag, resumeRead: !flag, resumeWrite: flag, atomicRename: !flag,
                sinkPublishesAtomically: flag, bulkRemove: !flag, copyWithinFileSystem: flag,
                checksums: flag ? [.md5, .sha256] : [], setModifiedOnWrite: !flag, setModified: flag,
                posixPermissions: !flag, symlinks: flag, trash: !flag, freeSpace: flag,
                maxConcurrentOperations: 7, readOnly: !flag, limited: flag)
            for decoded in try roundTrips(value) {
                #expect(decoded == value)
            }
        }
    }

    @Test func writeOptionsRoundTrip() throws {
        for mode in [WriteOptions.Mode.create, .truncate, .resume(at: 0), .resume(at: 1 << 40)] {
            for decoded in try roundTrips(mode) {
                #expect(decoded == mode)
            }
            let full = WriteOptions(
                mode: mode, expectedSize: 12, modified: stamp, permissions: 0o600, isDownload: true, uploadID: "id")
            for value in [full, WriteOptions(mode: mode)] {
                for decoded in try roundTrips(value) {
                    #expect(decoded == value)
                }
            }
        }
    }

    @Test func attributeChangesRoundTrip() throws {
        let full = AttributeChanges(
            modified: stamp, created: coarseStamp, permissions: 0o700, owner: "a", group: "b", locked: true,
            tags: ["Red", ""])
        for value in [full, AttributeChanges()] {
            for decoded in try roundTrips(value) {
                #expect(decoded == value)
            }
        }
    }
}
