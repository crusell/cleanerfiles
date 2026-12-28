import Foundation
import Testing
import VFS

@testable import LocalFS

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

@Suite(.tags(.unit, .local))
struct Unit_Local_EntryMaker {
    private func item(_ name: Data = Data("a".utf8), kind: Entry.Kind = .file, flags: UInt32 = 0) -> ItemAttributes {
        ItemAttributes(
            name: name, kind: kind, size: 5, modified: (100, 123), created: (50, 456), mode: 0o100_644,
            owner: getuid(), group: 4_000_000_000, flags: flags)
    }

    private func entry(
        _ item: ItemAttributes, posixPermissions: Bool = true, precision: Timestamp.Precision = .nanosecond
    ) throws -> Entry {
        let volume = VolumeFacts(
            caseSensitive: true, posixPermissions: posixPermissions, symlinks: true, readOnly: false, isLocal: true,
            precision: precision)
        var maker = EntryMaker(directory: .root, volume: volume)
        return try maker.entry(item)
    }

    @Test func attributesAreTakenOver() throws {
        let entry = try entry(item())
        #expect(entry.name.display == "a")
        #expect(entry.kind == .file)
        #expect(entry.size == 5)
        #expect(entry.modified == Timestamp(seconds: 100, nanoseconds: 123, precision: .nanosecond, zoneKnown: true))
        #expect(entry.created == Timestamp(seconds: 50, nanoseconds: 456, precision: .nanosecond, zoneKnown: true))
        #expect(entry.permissions?.mode == 0o644)
        #expect(entry.permissions?.owner == String(cString: getpwuid(getuid()).pointee.pw_name))
        #expect(entry.permissions?.group == "4000000000")
        #expect(entry.symlinkTarget == nil)
        #expect(!entry.isHidden)
        #expect(entry.backendSpecific.isEmpty)
    }

    @Test(arguments: [Entry.Kind.directory, .other])
    func onlyAFileHasASize(_ kind: Entry.Kind) throws {
        #expect(try entry(item(kind: kind)).size == nil)
    }

    /// A server or a damaged volume can report anything.
    @Test func aNegativeSizeIsUnknown() throws {
        var status = stat()
        status.st_mode = S_IFREG | 0o644
        status.st_size = -1
        #if canImport(Darwin)
            status.st_mtimespec.tv_nsec = .max
        #else
            status.st_mtim.tv_nsec = .max
        #endif
        let entry = try entry(ItemAttributes(name: Data("a".utf8), status: status))
        #expect(entry.kind == .file)
        #expect(entry.size == nil)
    }

    /// Something else can take the place of a link after its attributes were read.
    @Test func aLinkThatIsNoLongerOneHasNoTarget() throws {
        let entry = try entry(item(Data("dev".utf8), kind: .symlink))
        #expect(entry.kind == .symlink)
        #expect(entry.symlinkTarget == nil)
        #expect(throws: VFSError.self) { try self.entry(item(Data("missing-\(UUID())".utf8), kind: .symlink)) }
    }

    @Test func aLeadingDotHides() throws {
        #expect(try entry(item(Data(".a".utf8))).isHidden)
    }

    #if canImport(Darwin)
        @Test func flagsHideLockAndMarkAsDataless() throws {
            let hidden = try entry(item(flags: UInt32(UF_HIDDEN)))
            #expect(hidden.isHidden)
            #expect(hidden.backendSpecific.isEmpty)
            let locked = try entry(item(flags: UInt32(UF_IMMUTABLE)))
            #expect(!locked.isHidden)
            #expect(locked.backendSpecific == ["isLocked": "1"])
            #expect(try entry(item(flags: UInt32(SF_DATALESS))).backendSpecific == ["isDataless": "1"])
        }
    #endif

    @Test func aVolumeWithWholeSecondsGivesNoNanoseconds() throws {
        let entry = try entry(item(), precision: .second)
        #expect(entry.modified == Timestamp(seconds: 100, nanoseconds: 0, precision: .second, zoneKnown: true))
        #expect(entry.created == Timestamp(seconds: 50, nanoseconds: 0, precision: .second, zoneKnown: true))
    }

    @Test func aVolumeWithoutPermissionsGivesNone() throws {
        #expect(try entry(item(), posixPermissions: false).permissions == nil)
    }

    @Test func aNameThatIsNotUTF8KeepsItsBytes() throws {
        let raw = Data([0x61, 0xFF, 0x62])
        #expect(try entry(item(raw)).name.raw == raw)

        let path = try VFSPath.root.appending("d").appending(FileName(raw: raw))
        let bytes = withFilePath(path) { Data(bytes: $0, count: strlen($0)) }
        #expect(bytes == Data("/d/".utf8) + raw)
        #expect(withFilePath(.root) { String(cString: $0) } == "/")
    }

    /// A local volume has a Trash also when none is found, and a network volume only when one is.
    @Test(arguments: [
        (true, true, true, false), (true, false, true, false), (false, true, false, true), (false, false, true, true),
        (false, false, false, false),
    ])
    func theTrashDependsOnTheVolume(readOnly: Bool, isLocal: Bool, isFound: Bool, expected: Bool) {
        let volume = VolumeFacts(
            caseSensitive: true, posixPermissions: true, symlinks: true, readOnly: readOnly, isLocal: isLocal,
            precision: .nanosecond)
        #expect(volume.hasTrash(findsTrashDirectory: isFound) == expected)
    }
}
