import ConnectionStore
import Diagnostics
import EngineProtocol
import Foundation

/// The saved folder syncs (transfers.md section 18.2), which are stored with the connections.
extension RemoteConnections {
    public enum PresetRefusal: Error, Equatable, Sendable {
        case nameIsEmpty
        /// Another preset has it.
        case nameIsTaken
        /// The file of the presets cannot be read or written.
        case notStored
    }

    public func syncPreset(_ id: SyncPresetID) -> SyncPreset? { syncPresets.first { $0.id == id } }

    /// `replacing`: the user has agreed to replace the preset that has the name, which keeps its id. Returns the id.
    /// Names are compared as those of the transfer lists are.
    public func saveSyncPreset(
        _ spec: SyncSpec, as name: String, replacing: Bool
    ) async throws(PresetRefusal) -> SyncPresetID {
        let name = PreparedTransfersModel.trimmed(name)
        if name.isEmpty { throw .nameIsEmpty }
        guard let library = await library.value else { throw .notStored }
        let other = await library.contents.syncPresets.first { PreparedTransfersModel.isSame($0.name, name) }
        if !replacing, other != nil { throw .nameIsTaken }
        let preset = SyncPreset(id: other?.id ?? SyncPresetID(), name: name, spec: SyncPreset.Spec(spec))
        do {
            try await library.save(preset)
        } catch {
            throw notStored(error)
        }
        return preset.id
    }

    /// Save as Preset… of a preview. The window is then one of that preset.
    public func savePreset(
        of session: SyncSessionModel, as name: String, replacing: Bool
    ) async throws(PresetRefusal) {
        session.presetID = try await saveSyncPreset(
            session.plan?.spec ?? session.setup.spec, as: name, replacing: replacing)
    }

    public func deleteSyncPreset(_ id: SyncPresetID) async throws(PresetRefusal) {
        guard let library = await library.value else { throw .notStored }
        do {
            try await library.deleteSyncPreset(id)
        } catch {
            throw notStored(error)
        }
    }

    private func notStored(_ error: any Error) -> PresetRefusal {
        Log(.appCore).error("Cannot store the sync presets: \(.public(String(reflecting: type(of: error))))")
        return .notStored
    }
}
