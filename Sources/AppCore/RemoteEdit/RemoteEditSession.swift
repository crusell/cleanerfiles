import EngineProtocol
import Foundation
import Observation
import VFS

/// One file of a server that is open in an editor (transfers.md section 19). `RemoteEditRegistry` runs it.
@MainActor @Observable public final class RemoteEditSession: Identifiable {
    public enum State: Equatable, Sendable {
        /// From the server to the cache, to open it or after Discard Mine.
        case downloading
        case watching
        case uploading
        /// The file on the server has changed. Nothing is uploaded until the user decides.
        case conflict
        /// The changes are safe in the local copy.
        case failed(VFSError)
    }

    public let id: UUID
    /// As the pane shows it.
    public let location: Location
    public internal(set) var state = State.downloading
    /// Nil until the file is open.
    public internal(set) var editor: EditorApp?
    public internal(set) var lastUpload: Date?
    /// Discard Mine could not download the file, so it is still to be decided.
    public internal(set) var discardError: VFSError?
    /// The job of the upload that runs, asks or has failed.
    public internal(set) var job: JobID?

    /// The file itself. Another one than `location` for a link.
    @ObservationIgnored var remote: Location
    @ObservationIgnored var file: URL?
    /// What the server had at the last download or upload.
    @ObservationIgnored var baseline = Snapshot(size: nil, modified: nil, etag: nil)
    /// The local copy as the server has it. Nil if it was never so since the app was started.
    @ObservationIgnored var uploaded: LocalStamp?
    /// The local copy from before the upload that runs.
    @ObservationIgnored var sending: LocalStamp?

    /// Nothing but the session of an earlier run of the app, whose user has yet to say what becomes of it.
    @ObservationIgnored var waitsForUser = false
    /// Nobody edits the file any more.
    @ObservationIgnored var endsWhenUploaded = false
    /// The local copy whose changes the user has given up. A later save is another one.
    @ObservationIgnored var discarded: LocalStamp?
    /// The queue has shown the row of `job`, so without one the job is lost.
    @ObservationIgnored var hasRow = false
    /// The local copy was not there at the last look. An editor can move it aside for a moment.
    @ObservationIgnored var isMissing = false
    @ObservationIgnored var opening: Task<Void, Never>?
    @ObservationIgnored var watching: Task<Void, Never>?
    @ObservationIgnored var settling: Task<Void, Never>?

    init(_ location: Location, id: UUID = UUID()) {
        self.id = id
        self.location = location
        remote = location
    }

    public var name: String { location.path.name }

    /// Of the local copy. Nil if it is gone, or not there yet.
    var stamp: LocalStamp? { file.flatMap(LocalStamp.init) }

    /// Whether the local copy has something that the server does not, and that the user wants.
    var hasUnsentChanges: Bool { stamp.map { $0 != uploaded && $0 != discarded } ?? false }

    func discard() { discarded = stamp }

    func stop() {
        for task in [opening, watching, settling] { task?.cancel() }
    }
}

/// Of a file that is open in an editor.
package enum RemoteEditMark: Sendable {
    /// On its way to the Mac or to the server.
    case busy
    case editing
    /// Not uploaded: a conflict, or an error.
    case problem
}

/// A session in `edit-sessions.json`.
struct StoredEditSession: Codable {
    var id: UUID
    var location: Location
    var remote: Location
    var file: String
    var baseline: Snapshot
    var uploaded: LocalStamp?
    var editor: EditorApp
    var job: JobID?

    /// Nil until the file is open.
    @MainActor init?(_ session: RemoteEditSession) {
        guard let file = session.file, let editor = session.editor else { return nil }
        id = session.id
        location = session.location
        remote = session.remote
        self.file = file.path(percentEncoded: false)
        baseline = session.baseline
        uploaded = session.uploaded
        self.editor = editor
        job = session.job
    }

    @MainActor var session: RemoteEditSession {
        let session = RemoteEditSession(location, id: id)
        session.remote = remote
        session.file = URL(filePath: file, directoryHint: .notDirectory)
        session.baseline = baseline
        session.uploaded = uploaded
        session.editor = editor
        session.job = job
        return session
    }
}
