import EngineProtocol
import Foundation
import Testing
import VFS

@testable import TransferEngine

/// What makes the opening fast must not change what is read.
@Suite(.tags(.unit))
struct Unit_Transfer_RecoveryRows {
    private let server = FileSystemID.connection(UUID())

    /// Each location follows each other one, so that everything that they can have in common is met.
    @Test func aLocationIsReadLikeAnyOtherWhateverCameBeforeIt() throws {
        let strange = [
            "a", "b", "}]", "{", "{\"raw\":", "{\"display\":\"", "\\", "\"", "a}],[{", "å", "e\u{301}", " ",
        ]
        let undecodable = FileName(raw: Data([0xFF, 0x41]))
        let otherEncoding = FileName(raw: Data([0xE5]), display: "å")
        let names = strange.map { FileName(raw: Data($0.utf8)) } + [undecodable, otherEncoding]
        let folders = [VFSPath.root, try .root.appending("a"), try .root.appending("a").appending("}]")]
        var locations: [Location] = [Location(fileSystem: server, path: .root)]
        for folder in folders {
            for name in names { locations.append(Location(fileSystem: server, path: try folder.appending(name))) }
        }
        let plain = locations[1]
        let zip = FileSystemID.archive(container: plain)
        locations += [
            Location(fileSystem: .local, path: plain.path), Location(fileSystem: zip, path: plain.path),
            Location(fileSystem: zip, path: .root),
            Location(fileSystem: .archive(container: locations[2]), path: plain.path),
        ]

        // The order of the keys is not always the same.
        for formatting in [JSONEncoder.OutputFormatting(), .sortedKeys] {
            let encoder = JSONEncoder()
            encoder.outputFormatting = formatting
            let rows = try locations.map { (location: $0, data: try encoder.encode($0)) }
            for first in rows {
                for second in rows {
                    let decoder = RowDecoder()
                    for row in [first, second, first] {
                        let read = try decoder.location(from: row.data, of: "source")
                        #expect(read == row.location)
                        #expect(
                            read.path.components.map(\.display) == row.location.path.components.map(\.display))
                    }
                }
            }
        }
    }

    /// JSON of the same length, which differs only before or only after the name.
    @Test(arguments: [false, true])
    func theSameNameInAnotherPlaceIsNotTakenForTheFirst(pathIsFirst: Bool) throws {
        let first = Location(fileSystem: server, path: try .root.appending("folder").appending("name"))
        let otherServer = Location(fileSystem: .connection(UUID()), path: first.path)
        let otherFolder = Location(fileSystem: server, path: try .root.appending("holder").appending("name"))
        let decoder = RowDecoder()
        for location in [first, otherServer, first, otherFolder, first] {
            let path = String(decoding: try JSONEncoder().encode(location.path), as: UTF8.self)
            let fileSystem = String(decoding: try JSONEncoder().encode(location.fileSystem), as: UTF8.self)
            let members = ["\"path\":\(path)", "\"fileSystem\":\(fileSystem)"]
            let json = "{\((pathIsFirst ? members : members.reversed()).joined(separator: ","))}"
            #expect(try decoder.location(from: Data(json.utf8), of: "source") == location)
        }
    }

    @Test func aDamagedLocationIsRefusedAlsoAfterAGoodOne() throws {
        let folder = try VFSPath.root.appending("folder")
        func json(_ name: String) throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let location = Location(fileSystem: server, path: try folder.appending(name))
            return String(decoding: try encoder.encode(location), as: UTF8.self)
        }
        let good = try json("name")
        // "Li4=" is "..", which no path can hold.
        let damaged = [
            good.replacing("\"raw\":\"bmFtZQ==\"", with: "\"raw\":\"Li4=\""),
            good.replacing("\"raw\":\"bmFtZQ==\"", with: "\"raw\":7"), String(good.dropLast()), good + "x", "",
        ]
        for text in damaged {
            #expect(text != good)
            let decoder = RowDecoder()
            _ = try decoder.location(from: Data(good.utf8), of: "source")
            #expect(throws: (any Error).self) { try decoder.location(from: Data(text.utf8), of: "source") }
        }
    }

    @Test func aValueIsTheLastOneOnlyIfItIsTheSame() throws {
        let decoder = RowDecoder()
        for value in [[], ["a"], ["a"], ["b"], []] {
            #expect(try decoder.decode([String].self, from: JSONEncoder().encode(value), of: "warnings") == value)
        }
        // The same JSON as another type.
        #expect(try decoder.decode([Int].self, from: Data("[]".utf8), of: "warnings") == [])
    }
}
