import Foundation
import VFS

/// The texts of failed transfers and of warnings (ui.md section 11.3, design-spec.md section 24). They are made from the
/// case and from the domain and code of `.other`; no message of a server or of the engine goes into them.
extension VFSError {
    /// Why a transfer failed, for a row. nil for `cancelled`, which is never shown as an error.
    public var transferReason: String? {
        switch self {
        case .notFound: text("transfer.reason.notFound", "The item no longer exists.")
        case .alreadyExists: text("transfer.reason.alreadyExists", "An item with that name already exists.")
        case .permissionDenied:
            text("transfer.reason.permissionDenied", "The account or the location does not allow this.")
        case .notADirectory: text("transfer.reason.notADirectory", "The item is not a folder.")
        case .isADirectory: text("transfer.reason.isADirectory", "The item is a folder, not a file.")
        case .directoryNotEmpty: text("transfer.reason.directoryNotEmpty", "The folder still has contents.")
        case .insufficientSpace: text("transfer.reason.insufficientSpace", "The destination is full.")
        case .quotaExceeded: text("transfer.reason.quotaExceeded", "The destination is over its quota.")
        // The engine also uses it for a folder that would be put into itself.
        case .nameInvalid:
            text("transfer.reason.nameInvalid", "The name is not allowed, or the folder would be put into itself.")
        case .readOnly: text("transfer.reason.readOnly", "The location is read-only.")
        case .unsupported: text("transfer.reason.unsupported", "This server or location cannot do this.")
        case .authenticationFailed:
            text("transfer.reason.authenticationFailed", "The credentials were not accepted.")
        case .hostKeyRejected:
            text("transfer.reason.hostKeyRejected", "Stopped because the host key of the server was not trusted.")
        case .certificateRejected:
            text(
                "transfer.reason.certificateRejected", "Stopped because the certificate of the server was not trusted.")
        case .connectionLost: text("transfer.reason.connectionLost", "The connection dropped.")
        case .timedOut: text("transfer.reason.timedOut", "The server did not answer in time.")
        case .serverBusy: text("transfer.reason.serverBusy", "The server is too busy.")
        case .hostNotFound(let host):
            text("transfer.reason.hostNotFound", "The server “\(host)” could not be found.")
        case .connectionRefused: text("transfer.reason.connectionRefused", "The server refused the connection.")
        case .cancelled: nil
        case .protocolViolation: Self.generalReason
        case .other(let domain, let code, _): Self.reason(domain: domain, code: code)
        }
    }

    /// The technical detail for a tooltip: the name of the case and, for `other`, domain and code. Never the message.
    public var technicalDetail: String {
        switch self {
        case .notFound: "notFound"
        case .alreadyExists: "alreadyExists"
        case .permissionDenied: "permissionDenied"
        case .notADirectory: "notADirectory"
        case .isADirectory: "isADirectory"
        case .directoryNotEmpty: "directoryNotEmpty"
        case .insufficientSpace: "insufficientSpace"
        case .quotaExceeded: "quotaExceeded"
        case .nameInvalid: "nameInvalid"
        case .readOnly: "readOnly"
        case .unsupported: "unsupported"
        case .authenticationFailed: "authenticationFailed"
        case .hostKeyRejected: "hostKeyRejected"
        case .certificateRejected: "certificateRejected"
        case .connectionLost: "connectionLost"
        case .timedOut: "timedOut"
        case .serverBusy: "serverBusy"
        case .hostNotFound: "hostNotFound"
        case .connectionRefused: "connectionRefused"
        case .cancelled: "cancelled"
        case .protocolViolation: "protocolViolation"
        case .other(let domain, let code, _): "other \(domain) \(code)"
        }
    }

    private static var generalReason: String {
        text("transfer.reason.general", "Something unexpected went wrong.")
    }

    private static func reason(domain: String, code: Int) -> String {
        switch (domain, code) {
        // The codes of Sources/TransferEngine/Execution/ExecutionErrors.swift, which PaneUI cannot import.
        case ("TransferEngine", 1):
            text("transfer.reason.engine.itemIncomplete", "The source or the destination of this item is missing.")
        case ("TransferEngine", 2): text("transfer.reason.engine.sourceChanged", "The original has changed.")
        case ("TransferEngine", 3):
            text("transfer.reason.engine.copyHasWrongSize", "The copy is not the same size as the original.")
        case ("TransferEngine", 4):
            text("transfer.reason.engine.copySizeUnknown", "The size of the copy could not be checked.")
        case ("TransferEngine", 5):
            text("transfer.reason.engine.linkTargetUnknown", "The target of the symbolic link could not be read.")
        case ("TransferEngine", 6):
            text(
                "transfer.reason.engine.copyHasWrongTarget",
                "The copied symbolic link does not point where the original does.")
        case ("TransferEngine", 7):
            text("transfer.reason.engine.replacedHoldsSource", "The folder to be replaced contains the original.")
        case ("TransferEngine", 8):
            text("transfer.reason.engine.replacedIsInUse", "Another transfer is writing to the folder to be replaced.")
        case ("TransferEngine", 9):
            text("transfer.reason.engine.copyDiffers", "The copy failed verification.")
        case ("TransferEngine", 10):
            text("transfer.reason.engine.sourcesNotListed", "Some of the chosen items could not be listed.")
        case ("TransferEngine", 11):
            text(
                "transfer.reason.engine.blockedByEarlierFailure",
                "Blocked by an earlier failure: the item that has the new name could not be renamed.")
        case ("TransferEngine", 12):
            text(
                "transfer.reason.engine.newNamesCollide",
                "Two of the new names differ only in case, which this location does not allow.")
        case ("VFS", 1):
            text("transfer.reason.attributesNotSet", "The date or the permissions of the file could not be set.")
        case ("EngineService", 1): text("transfer.reason.queueNotOpen", "The transfer queue is not open.")
        case ("EngineService", 2): text("transfer.reason.jobGone", "The transfer is no longer in the queue.")
        case ("EngineService", 3):
            text("transfer.reason.comparisonGone", "The comparison is no longer there. Compare the folders again.")
        case ("POSIX", Int(EBUSY)): text("transfer.reason.busy", "The item is in use.")
        default: generalReason
        }
    }

    private func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        Self.text(key, value)
    }

    private static func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, bundle: .module)
    }
}

/// The warning codes of an item, as Sources/TransferEngine/Execution/ExecutionErrors.swift writes them.
public enum TransferWarningText {
    /// nil for a code that this version does not know.
    public static func text(for code: String) -> String? {
        func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
            String(localized: key, defaultValue: value, bundle: .module)
        }
        return switch code {
        case "sourceNotRemoved":
            text("transfer.warning.sourceNotRemoved", "Copied, but the original could not be removed.")
        case "replacedFileNotRemoved":
            text(
                "transfer.warning.replacedFileNotRemoved",
                "The replaced file could not be removed. It is still there with the extension .cfmold.")
        case "dateUnclear":
            text("transfer.warning.dateUnclear", "Skipped because the dates do not show which file is newer.")
        case "sameFile":
            text("transfer.warning.sameFile", "Skipped because the original and the destination are the same file.")
        case "symlinkSkipped":
            text("transfer.warning.symlinkSkipped", "Skipped because the destination has no symbolic links.")
        case "attributesDropped":
            text("transfer.warning.attributesDropped", "Some dates, permissions or other attributes could not be kept.")
        case "keptTemporaryName":
            text(
                "transfer.warning.keptTemporaryName",
                "Look for the item in its folder under a temporary name that begins with .cfm-rename-.")
        // `SkipReason`, of the items of a sync.
        case "changedSinceComparison":
            text(
                "transfer.warning.changedSinceComparison",
                "Skipped because the item has changed since the folders were compared.")
        case "excludedItemAppeared":
            text(
                "transfer.warning.excludedItemAppeared",
                "Skipped because the folder now contains an item that the sync leaves alone.")
        case "overrideRefused":
            text(
                "transfer.warning.overrideRefused",
                "Skipped because the chosen action is not possible, or could lose something.")
        case "noTrash":
            text(
                "transfer.warning.noTrash",
                "Not deleted because the disk of the item has no Trash. Turn off moving deleted items to the Trash to delete it for good."
            )
        default: nil
        }
    }
}
