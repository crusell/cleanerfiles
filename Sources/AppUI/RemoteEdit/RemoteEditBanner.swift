import AppCore
import EngineProtocol
import Foundation
import PaneUI
import SwiftUI
import VFS

/// What the banner of a pane says about the files of its server that are open in an editor (design-spec.md section 16.1).
struct RemoteEditBannerContent: Equatable {
    enum Action { case uploadNow, retryNow, stopEditing, overwrite, discardMine, showLocalCopy }
    enum Kind {
        case watching, uploading, conflict, failed

        var actions: [Action] {
            switch self {
            case .watching: [.uploadNow, .stopEditing]
            case .uploading: [.stopEditing]
            case .conflict: [.overwrite, .discardMine]
            case .failed: [.retryNow, .showLocalCopy, .stopEditing]
            }
        }
    }

    struct Row: Equatable, Identifiable {
        let id: UUID
        let kind: Kind
        let text: String
        var actions: [Action] { kind.actions }
    }

    /// What the user should not miss.
    let urgent: [Row]
    let others: [Row]
    var isEmpty: Bool { urgent.isEmpty && others.isEmpty }
    /// Neutral while nothing is wrong.
    var tint: Color { urgent.first?.kind.colour ?? .secondary }

    /// Of every folder of the server, so that a question is not missed in another folder.
    @MainActor init(_ connection: ConnectionID, edits: RemoteEditRegistry, locale: Locale = .current) {
        let rows = edits.sessions.filter { $0.location.fileSystem.connectionID == connection }.compactMap {
            Self.row($0, edits, locale)
        }
        urgent = rows.filter { $0.kind == .conflict || $0.kind == .failed }
        others = rows.filter { $0.kind == .watching || $0.kind == .uploading }
    }

    @MainActor private static func row(
        _ session: RemoteEditSession, _ edits: RemoteEditRegistry, _ locale: Locale
    ) -> Row? {
        func text(_ key: String.LocalizationValue) -> String {
            String(localized: key, bundle: .module, locale: locale)
        }
        func bytes(_ count: UInt64) -> String {
            Int64(clamping: count).formatted(ByteCountFormatStyle(style: .file, locale: locale))
        }
        let name = VisibleName.isolated(session.name)
        let editor = session.editor?.name ?? ""
        switch session.state {
        case .downloading:
            return nil
        case .watching:
            let line =
                session.lastUpload.map {
                    let time = $0.formatted(Date.FormatStyle(date: .omitted, time: .standard, locale: locale))
                    return text("remoteEdit.watching \(name) \(editor) \(time)")
                } ?? text("remoteEdit.watching \(name) \(editor)")
            return Row(id: session.id, kind: .watching, text: line)
        case .uploading:
            // Only here, or the banner would be made again for every progress of any transfer.
            let line =
                edits.upload(of: session)?.progress.map {
                    text("remoteEdit.uploading \(name) \(bytes($0.bytesDone)) \(bytes($0.bytesTotal))")
                } ?? text("remoteEdit.uploading \(name)")
            return Row(id: session.id, kind: .uploading, text: line)
        case .conflict:
            let question = edits.question(of: session)
            var line: String
            if let question, question.destination == nil {
                line = text("remoteEdit.conflict.deleted \(name)")
            } else if let modified = question?.destination?.modified {
                line = text("remoteEdit.conflict \(name) \(modified.formatted(locale, .current))")
            } else {
                line = text("remoteEdit.conflict \(name)")
            }
            if let reason = session.discardError?.transferReason {
                line += " " + text("remoteEdit.discardFailed \(reason)")
            }
            return Row(id: session.id, kind: .conflict, text: line)
        case .failed(let error):
            let line =
                if error == .connectionLost {
                    text("remoteEdit.offline \(name)")
                } else if let reason = error.transferReason {
                    text("remoteEdit.failed \(name) \(reason)")
                } else {
                    text("remoteEdit.notUploaded \(name)")
                }
            return Row(id: session.id, kind: .failed, text: line)
        }
    }
}

struct RemoteEditBanner: View {
    let content: RemoteEditBannerContent
    let edits: RemoteEditRegistry

    /// Of several that need nothing. A single one always shows.
    @State private var showsAll = false

    var body: some View {
        if !content.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(content.urgent) { row($0) }
                if content.others.count > 1 { summary(content.others.count) }
                if content.others.count == 1 || showsAll {
                    ForEach(content.others) { row($0) }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("remoteEdit.banner")
        }
    }

    private func summary(_ count: Int) -> some View {
        line("pencil.circle", .accentColor, String(localized: "remoteEdit.several \(count)", bundle: .module)) {
            Button(
                showsAll
                    ? String(localized: "remoteEdit.hide", bundle: .module)
                    : String(localized: "remoteEdit.show", bundle: .module)
            ) { showsAll.toggle() }
        }
    }

    private func row(_ row: RemoteEditBannerContent.Row) -> some View {
        line(row.kind.symbol, row.kind.colour, row.text) {
            ForEach(row.actions, id: \.self) { action in
                Button(action.title) { perform(action, on: row.id) }
            }
        }
    }

    private func line(
        _ symbol: String, _ colour: Color, _ text: String, @ViewBuilder buttons: () -> some View
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            // The text says the same.
            Image(systemName: symbol).foregroundStyle(colour).accessibilityHidden(true)
            Text(verbatim: text).lineLimit(4).fixedSize(horizontal: false, vertical: true).help(text)
                .frame(maxWidth: .infinity, alignment: .leading)
            buttons()
        }
    }

    private func perform(_ action: RemoteEditBannerContent.Action, on id: UUID) {
        guard let session = edits.sessions.first(where: { $0.id == id }) else { return }
        switch action {
        case .uploadNow, .retryNow: edits.uploadNow(session)
        case .stopEditing: edits.stop(session)
        case .overwrite: edits.overwrite(session)
        case .discardMine: edits.discardMine(session)
        case .showLocalCopy: edits.showLocalCopy(session)
        }
    }
}

extension RemoteEditBannerContent.Kind {
    fileprivate var symbol: String {
        switch self {
        case .watching: "pencil.circle"
        case .uploading: "arrow.up.circle"
        case .conflict: "exclamationmark.triangle"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

    fileprivate var colour: Color {
        switch self {
        case .watching, .uploading: .accentColor
        case .conflict: .orange
        case .failed: .red
        }
    }
}

extension RemoteEditBannerContent.Action {
    fileprivate var title: String {
        switch self {
        case .uploadNow: String(localized: "remoteEdit.uploadNow", bundle: .module)
        case .retryNow: String(localized: "remoteEdit.retryNow", bundle: .module)
        case .stopEditing: String(localized: "remoteEdit.stopEditing", bundle: .module)
        case .overwrite: String(localized: "remoteEdit.overwrite", bundle: .module)
        case .discardMine: String(localized: "remoteEdit.discardMine", bundle: .module)
        case .showLocalCopy: String(localized: "remoteEdit.showLocalCopy", bundle: .module)
        }
    }
}
