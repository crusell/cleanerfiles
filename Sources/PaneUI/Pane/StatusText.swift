import AppCore
import Foundation
import VFS

/// The files of the folder that are open in an editor.
struct PaneEdits: Equatable {
    var count = 0
    /// One that is on its way to the Mac.
    var opening: String?
}

/// The line of the status bar (design-spec.md sections 2.3 and 9.2). No associated value of an error goes into it but the
/// domain and code of `.other` (ui.md section 11.3).
func statusText(_ summary: PaneSummary, edits: PaneEdits = PaneEdits(), locale: Locale = .current) -> String {
    func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, bundle: .module, locale: locale)
    }
    func bytes(_ count: UInt64) -> String {
        Int64(clamping: count).formatted(ByteCountFormatStyle(style: .file, locale: locale))
    }
    func items(_ count: Int) -> String {
        text("pane.status.items", "\(count) items")
    }
    /// The note and the free space go with what the folder holds.
    func contents(_ counts: String) -> String {
        var line = counts
        if let free = summary.freeSpace {
            line = text("pane.status.freeSpace", "\(line) · \(bytes(free)) available")
        }
        let note: String? =
            switch summary.note {
            case .folderGone(let name):
                text(
                    "pane.status.note.folderGone",
                    "“\(name)” is gone, showing the nearest folder that still exists")
            case .volumeGone(let name):
                text("pane.status.note.volumeGone", "The volume “\(name)” is gone, showing your home folder")
            case .notInShare(let folder):
                text("pane.status.note.notInShare", "“\(folder)” isn’t on the share, showing its top folder")
            case nil: nil
            }
        if let note {
            line = text("pane.status.note", "\(note) · \(line)")
        }
        if let name = edits.opening { return text("pane.status.opening", "Opening “\(name)”…") }
        if edits.count > 0 { line = text("pane.status.edits", "\(line) · \(edits.count) files being edited") }
        return line
    }

    switch summary.state {
    case .notConnected: return text("pane.status.notConnected", "Not connected")
    case .connecting: return text("pane.status.connecting", "Connecting")
    case .loading:
        return summary.isSearch
            ? text("pane.status.searching", "Searching…") : text("pane.status.loading", "Loading…")
    case .loadingMore(let count):
        return summary.isSearch
            ? text("pane.status.searchingMore", "Searching… \(count) found so far")
            : text("pane.status.loadingMore", "Loading… \(count) items so far")
    case .refreshing: return text("pane.status.updating", "Updating…")
    case .content:
        var counts = items(summary.itemCount)
        if summary.selectedCount > 0 {
            if let size = summary.selectedSize {
                counts = text(
                    "pane.status.selectedWithSize", "\(counts), \(summary.selectedCount) selected (\(bytes(size)))")
            } else {
                counts = text("pane.status.selected", "\(counts), \(summary.selectedCount) selected")
            }
        }
        return contents(counts)
    case .emptyFolder: return contents(items(0))
    case .noResults: return text("pane.status.noResults", "0 results")
    case .accessNeeded: return text("pane.status.accessNeeded", "Access not granted")
    case .reconnecting: return text("pane.status.reconnecting", "Reconnecting")
    case .waitingForService: return text("pane.status.waitingForService", "Waiting for the background service")
    case .offline: return text("pane.status.offline", "Offline")
    case .disconnected: return text("pane.status.disconnected", "Disconnected")
    case .error(let error):
        switch error {
        case .notFound: return text("pane.status.error.notFound", "Not found")
        case .alreadyExists: return text("pane.status.error.alreadyExists", "Item already exists")
        case .permissionDenied: return text("pane.status.error.permissionDenied", "Permission denied")
        case .notADirectory: return text("pane.status.error.notADirectory", "Not a folder")
        case .isADirectory: return text("pane.status.error.isADirectory", "Is a folder")
        case .directoryNotEmpty: return text("pane.status.error.directoryNotEmpty", "Folder not empty")
        case .insufficientSpace: return text("pane.status.error.insufficientSpace", "Not enough free space")
        case .quotaExceeded: return text("pane.status.error.quotaExceeded", "Quota exceeded")
        case .nameInvalid: return text("pane.status.error.nameInvalid", "Name not allowed")
        case .readOnly: return text("pane.status.error.readOnly", "Read-only")
        case .unsupported: return text("pane.status.error.unsupported", "Not supported here")
        case .authenticationFailed:
            return text("pane.status.error.authenticationFailed", "Authentication failed")
        case .hostKeyRejected: return text("pane.status.error.hostKeyRejected", "Host key not trusted")
        case .certificateRejected: return text("pane.status.error.certificateRejected", "Certificate not trusted")
        case .connectionLost: return text("pane.status.error.connectionLost", "Connection lost")
        case .timedOut: return text("pane.status.error.timedOut", "Timed out")
        case .serverBusy: return text("pane.status.error.serverBusy", "Server busy")
        case .hostNotFound: return text("pane.status.error.hostNotFound", "Server not found")
        case .connectionRefused: return text("pane.status.error.connectionRefused", "Connection refused")
        case .cancelled: return text("pane.status.error.cancelled", "Cancelled")
        case .protocolViolation:
            return text("pane.status.error.protocolViolation", "Unexpected reply from the server")
        case .other(let domain, let code, _):
            // A code is a name, so it is not grouped as a number is.
            return text("pane.status.error.other", "Unexpected error (\(domain) \(String(code)))")
        }
    }
}
