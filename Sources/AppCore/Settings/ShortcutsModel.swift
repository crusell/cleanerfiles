import Observation

/// Settings › Shortcuts: records a chord for a command, and says what stands in the way (ui.md section 3.3).
@MainActor @Observable public final class ShortcutsModel {
    public struct Recording: Equatable {
        public let command: Command
        /// The chord that the new one replaces. nil for one more.
        public let replaced: KeyChord?
        public fileprivate(set) var problem: Problem?
    }

    public enum Problem: Equatable {
        /// Of macOS, or a key that types or selects.
        case cannotBeUsed(KeyChord)
        /// `replace()` takes it from the command.
        case used(KeyChord, by: Command)
    }

    public private(set) var recording: Recording?

    @ObservationIgnored private let settings: SettingsModel
    /// What waits for `replace()`, and the chord that the other command has.
    @ObservationIgnored private var pending: (chord: KeyChord, conflict: KeyChord)?

    public init(settings: SettingsModel) { self.settings = settings }

    /// Another preset ends the recording, because its rows can have other chords.
    public var preset: ShortcutPreset {
        get { settings.shortcutPreset }
        set {
            cancel()
            settings.shortcutPreset = newValue
        }
    }

    /// A conflict is answered with its buttons, also by key.
    public var takesKeys: Bool {
        guard let recording else { return false }
        if case .used = recording.problem { return false }
        return true
    }

    public func record(_ command: Command, replacing chord: KeyChord? = nil) {
        recording = Recording(command: command, replaced: chord)
        pending = nil
    }

    public func cancel() {
        recording = nil
        pending = nil
    }

    /// A key press while recording. `typed` is the same press with ⇧ as part of the character, such as ⌘+ for ⇧⌘= on a US
    /// keyboard, because a command can have either.
    public func press(_ chord: KeyChord, typed: KeyChord? = nil) {
        guard let recording else { return }
        let same = [chord] + (typed.map { [$0] } ?? [])
        guard same.allSatisfy(\.canBeRecorded) else {
            self.recording?.problem = .cannotBeUsed(chord)
            pending = nil
            return
        }
        for used in same {
            if let command = settings.shortcuts.command(for: used), command != recording.command {
                self.recording?.problem = .used(used, by: command)
                pending = (chord, used)
                return
            }
        }
        finish(with: chord)
    }

    /// Takes the chord from the command that has it.
    public func replace() {
        guard case .used(_, let other)? = recording?.problem, let pending else { return }
        // Only if the user has changed it: a chord of the preset goes by itself.
        if let chords = settings.shortcutOverrides[other] {
            settings.shortcutOverrides[other] = chords.filter { $0 != pending.conflict }
        } else if pending.chord != pending.conflict {
            settings.shortcutOverrides[other] = settings.shortcuts.chords(for: other).filter { $0 != pending.conflict }
        }
        finish(with: pending.chord)
    }

    public func remove(_ chord: KeyChord, of command: Command) {
        cancel()
        set(settings.shortcuts.chords(for: command).filter { $0 != chord }, for: command)
    }

    public var canRestore: Bool { settings.shortcutPreset != .cleaner || !settings.shortcutOverrides.isEmpty }

    /// The shortcuts of the app as they came.
    public func restoreDefaults() {
        cancel()
        settings.shortcutOverrides = [:]
        settings.shortcutPreset = .cleaner
    }

    private func finish(with chord: KeyChord) {
        guard let recording else { return }
        var chords = settings.shortcuts.chords(for: recording.command)
        if !chords.contains(chord) {
            if let index = recording.replaced.flatMap(chords.firstIndex) {
                chords[index] = chord
            } else {
                chords.append(chord)
            }
            set(chords, for: recording.command)
        }
        cancel()
    }

    private func set(_ chords: [KeyChord], for command: Command) {
        let isPreset = chords == settings.shortcutPreset.table.chords(for: command)
        settings.shortcutOverrides[command] = isPreset ? nil : chords
    }
}
