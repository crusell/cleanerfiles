import AppKit
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

/// The alerts and the banner of edited files. Nothing is shown, and no app is opened.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
final class Unit_App_RemoteEditViews {
    private let connection = ConnectionID()
    private let engine = FakeEngine()
    private let transfers: TransferQueueModel
    private let edits: RemoteEditRegistry
    private let root = FileManager.default.temporaryDirectory.appending(path: "RemoteEditViews-\(UUID())")
    private let british = Locale(identifier: "en_GB")

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var jobs = engine.engine
        jobs.send = { [root, send = jobs.send] request in
            guard case .fetchToCache(let file, .edit, _) = request else { return try await send(request) }
            let copy = root.appending(path: file.path.components.last!.display)
            try Data("a".utf8).write(to: copy)
            return .cachedFile(
                CachedFile(
                    path: copy.path(percentEncoded: false), snapshot: Snapshot(size: 1, modified: nil, etag: nil)))
        }
        transfers = TransferQueueModel(engine: jobs)
        edits = RemoteEditRegistry(
            engine: jobs, transfers: transfers, connections: ConnectionStates(),
            system: RemoteEditSystem(
                open: { _, _ in EditorApp(bundleID: "test.editor", name: "Editor") }, isRunning: { _ in true },
                reveal: { _ in }, watch: { _ in AsyncStream { _ in } }),
            stat: { file, _ in
                Entry(
                    name: file.path.components.last!, kind: .file, size: 1, isHidden: false, backendSpecific: [:])
            }, store: nil)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    private func open(_ name: String) async throws -> RemoteEditSession {
        let path = try VFSPath.root.appending(FileName(raw: Data(name.utf8)))
        edits.edit(Location(fileSystem: .connection(connection), path: path))
        let session = try #require(edits.sessions.last)
        try await wait("the file to open") { session.state == .watching }
        return session
    }

    private var content: RemoteEditBannerContent { RemoteEditBannerContent(connection, edits: edits, locale: british) }

    /// Without the marks that keep the direction of a name apart.
    private func plain(_ text: String?) -> String? {
        text.map { String($0.unicodeScalars.filter { !(0x2066...0x2069).contains($0.value) }) }
    }

    @Test("The banner says what goes on with the file and offers what can be done")
    func banner() async throws {
        #expect(content.isEmpty)
        let session = try await open("a.txt")
        #expect(RemoteEditBannerContent(ConnectionID(), edits: edits).isEmpty, "Another server")
        #expect(plain(content.others.first?.text) == "“a.txt” is open in Editor. Saved changes upload automatically.")
        #expect(content.others.first?.actions == [.uploadNow, .stopEditing])
        session.lastUpload = Date(timeIntervalSince1970: 0)
        #expect(
            plain(content.others.first?.text)?.hasPrefix(
                "“a.txt” is open in Editor. Saved changes upload automatically · last upload ") == true)
        session.state = .uploading
        #expect(plain(content.others.first?.text) == "Uploading “a.txt”…" && content.urgent.isEmpty)
        session.state = .conflict
        #expect(content.urgent.first?.actions == [.overwrite, .discardMine] && content.others.isEmpty)
        #expect(
            plain(content.urgent.first?.text)
                == "“a.txt” changed on the server since you opened it. Your saved changes aren’t uploaded yet.")
        session.discardError = .timedOut
        #expect(
            content.urgent.first?.text.hasSuffix(
                "The file of the server could not be downloaded: The server did not answer in time.") == true)
    }

    @Test(
        "A failure says why, and that the changes are safe",
        arguments: [
            (
                VFSError.connectionLost,
                "Upload of “a.txt” failed: the connection is lost. Your edits are safe in the local copy. "
                    + "Will retry when reconnected."
            ),
            (
                .quotaExceeded,
                "Upload of “a.txt” failed: The destination is over its quota. Your edits are safe in the local copy."
            ),
            (.cancelled, "Your changes to “a.txt” are not uploaded. They are safe in the local copy."),
        ])
    func failure(_ error: VFSError, _ text: String) async throws {
        try await open("a.txt").state = .failed(error)
        #expect(plain(content.urgent.first?.text) == text)
        #expect(content.urgent.first?.actions == [.retryNow, .showLocalCopy, .stopEditing])
    }

    @Test("What needs the user stays apart from the others")
    func several() async throws {
        for name in ["a.txt", "b.txt", "c.txt"] { _ = try await open(name) }
        edits.sessions[1].state = .conflict
        #expect(content.urgent.count == 1 && content.others.count == 2)
    }

    @Test("Every alert has a title, a text and its buttons")
    func alerts() {
        let cases: [(RemoteEditRegistry.Prompt, String, [String])] = [
            (
                .unsent(names: ["a.txt"]), "Upload your latest changes to “a.txt” before closing?",
                ["Upload", "Discard", "Cancel"]
            ),
            (
                .unsent(names: ["a", "b"]), "Upload your latest changes to 2 files before closing?",
                ["Upload", "Discard", "Cancel"]
            ),
            (
                .recovered(name: "a.txt"), "Your changes to “a.txt” were not uploaded",
                ["Upload", "Discard", "Show Local Copy"]
            ),
            (.cannotOpen(name: "a.txt", .timedOut), "“a.txt” could not be opened for editing", ["OK"]),
            (.notUploaded(names: ["a.txt"]), "Your changes to “a.txt” could not be uploaded", ["OK"]),
            (.notUploaded(names: ["a", "b"]), "Your changes to 2 files could not be uploaded", ["OK"]),
            (.copyRemoved(name: "a.txt"), "The local copy of “a.txt” was removed", ["OK"]),
        ]
        for (prompt, title, buttons) in cases {
            let (alert, choices) = RemoteEditPrompt.alert(for: prompt)
            #expect(plain(alert.messageText) == title)
            #expect(!alert.informativeText.isEmpty && !alert.informativeText.contains("remoteEdit."))
            #expect(alert.buttons.map(\.title) == buttons && choices.count == buttons.count)
        }
    }

    @Test("The buttons answer, and the next message waits for the one before")
    func answering() async throws {
        var shown: [(alert: NSAlert, respond: QuitPrompt.Respond)] = []
        let prompt = RemoteEditPrompt(edits: edits) { shown.append(($0, $1)) }
        let session = try await open("a.txt")
        try Data("mine".utf8).write(to: root.appending(path: "a.txt"))
        edits.stop(session)
        try await wait("the first message") { shown.count == 1 }
        edits.stop(session)
        try await Task.sleep(for: .milliseconds(20))
        #expect(shown.count == 1)
        shown[0].respond(.alertThirdButtonReturn)
        #expect(shown.count == 2 && edits.sessions.count == 1)
        shown[1].respond(.alertSecondButtonReturn)
        try await wait("the end of the session") { edits.sessions.isEmpty }
        withExtendedLifetime(prompt) {}
    }

    @Test(
        "A script is opened to be edited and not to be run",
        arguments: ["a.txt", "a.command", "a.tool", "a.sh", "a", "a.zzzz"])
    func editor(_ name: String) throws {
        let file = root.appending(path: name)
        try Data("echo".utf8).write(to: file)
        let app = try #require(RemoteEditSystem.editor(for: file))
        #expect(Bundle(url: app)?.bundleIdentifier != "com.apple.Terminal")
    }

    @Test("The chosen app opens every kind of file, and the default one when it is gone or is Terminal")
    func chosenEditor() throws {
        func chosen(_ name: String, _ bundleID: String) -> URL? {
            RemoteEditSystem.editor(
                for: root.appending(path: name), chosen: EditorApp(bundleID: bundleID, name: "Chosen"))
        }
        for name in ["a.png", "a.command", "a"] {
            try Data("echo".utf8).write(to: root.appending(path: name))
            let app = try #require(chosen(name, "com.apple.TextEdit"))
            #expect(EditorApp(applicationAt: app) == EditorApp(bundleID: "com.apple.TextEdit", name: "TextEdit"))
            let standard = RemoteEditSystem.editor(for: root.appending(path: name))
            #expect(chosen(name, "test.no-such-app") == standard && chosen(name, "com.apple.Terminal") == standard)
        }
        let terminal = try #require(NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal"))
        #expect(EditorApp(applicationAt: terminal) == nil && EditorApp(applicationAt: root) == nil)
    }

    @Test("An app that runs files cannot be the editor, whoever made it")
    func otherTerminal() throws {
        func app(_ role: String) throws -> URL {
            let app = root.appending(path: "\(role).app")
            try FileManager.default.createDirectory(
                at: app.appending(path: "Contents"), withIntermediateDirectories: true)
            let info: [String: Any] = [
                "CFBundleIdentifier": "test.\(role)",
                "CFBundleDocumentTypes": [["CFBundleTypeRole": "Editor"], ["CFBundleTypeRole": role]],
            ]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: app.appending(path: "Contents/Info.plist"))
            return app
        }
        #expect(try EditorApp(applicationAt: app("Shell")) == nil)
        #expect(try EditorApp(applicationAt: app("Viewer")) == EditorApp(bundleID: "test.Viewer", name: "Viewer"))
    }
}
