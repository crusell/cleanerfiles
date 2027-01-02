import ConnectionStore
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

/// A preset stores what the engine compares. ConnectionStore has its own suite of this name.
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_SyncPresets {
    /// Every mode, direction, comparison and value of a check box at least once, and no default twice.
    private static func specs() throws -> [SyncSpec] {
        let left = try location("a")
        let right = try location("b", in: .connection(UUID()))
        return [
            SyncSpec(left: left, right: right),
            SyncSpec(
                left: right, right: left, mode: .twoWay, direction: .rightToLeft, compareBy: .sizeOnly,
                exclude: ["*.tmp", "a b"], includeHidden: false, trashLocalDeletions: true, preserveModified: true),
            SyncSpec(
                left: left, right: right, mode: .mirror, compareBy: .checksum, exclude: [], includeHidden: true,
                trashLocalDeletions: false, preserveModified: true),
            SyncSpec(left: left, right: right, mode: .mirror, preserveModified: false),
        ]
    }

    @Test func aSpecAndThatOfAPresetConvertBothWays() throws {
        for spec in try Self.specs() {
            let preset = SyncPreset.Spec(spec)
            #expect(SyncSpec(preset) == spec)
            #expect(SyncPreset.Spec(SyncSpec(preset)) == preset)
        }
    }

    @Test func theJSONOfOneDecodesAsTheOther() throws {
        for spec in try Self.specs() {
            let preset = SyncPreset.Spec(spec)
            let (encoder, decoder) = (JSONEncoder(), JSONDecoder())
            #expect(try decoder.decode(SyncPreset.Spec.self, from: encoder.encode(spec)) == preset)
            #expect(try decoder.decode(SyncSpec.self, from: encoder.encode(preset)) == spec)
        }
    }
}
