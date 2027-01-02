import ConnectionStore
import EngineProtocol
import Observation
import VFS

/// The Connections window (ui.md section 7): the list, the editor of the selected connection, Test Connection and
/// Connect.
@MainActor @Observable public final class ConnectionsModel {
    public let list: ConnectionListModel
    public let test: ConnectionTestModel
    public let states: ConnectionStates
    /// For the one selected connection, or a new one that is not saved yet.
    public private(set) var editor: ConnectionEditorModel?
    /// For completing the Host field. Empty when the engine cannot tell.
    public private(set) var sshAliases: [String] = []
    public private(set) var connecting: ConnectionID?
    private var connectFailure: (connection: ConnectionID, error: VFSError)?

    /// The frontmost main window, which Connect opens in. nil when none is open.
    public var target: WindowID? { window()?.model.id }

    @ObservationIgnored private let coordinator: PromptCoordinator
    @ObservationIgnored private let window: @MainActor () -> MainWindow?
    @ObservationIgnored private var library: ConnectionLibrary?
    /// The connection of `add`, until it is saved or something else is selected.
    @ObservationIgnored private var new: ConnectionSpec?
    /// The selection that the editor is for.
    @ObservationIgnored private var selection: Set<ConnectionID> = []
    /// The editors that have been used, so that one that is left and selected again still has its work in progress and its
    /// text that is not valid.
    @ObservationIgnored private var editors: [ConnectionID: ConnectionEditorModel] = [:]
    /// The work of the editors that have been left.
    @ObservationIgnored private var finishing: Task<Void, Never>?

    /// That of the engine, and of the mounts of SMB shares.
    public func state(of id: ConnectionID) -> ConnectionState? { remote?.state(of: id) ?? states.states[id] }
    @ObservationIgnored private let remote: RemoteConnections?

    package init(
        list: ConnectionListModel, test: ConnectionTestModel, coordinator: PromptCoordinator,
        remote: RemoteConnections? = nil, window: @escaping @MainActor () -> MainWindow?
    ) {
        self.list = list
        self.test = test
        self.coordinator = coordinator
        self.remote = remote
        self.window = window
        states = coordinator.connections
        observe()
        Task { [weak self, library = list.library] in
            let library = await library.value
            self?.library = library
            self?.update()
        }
    }

    // MARK: - The editor

    public func add(_ protocol: ConnectionProtocol) {
        test.cancel()
        retireEditor()
        new = ConnectionSpec(protocol: `protocol`, host: "")
        new?.maxTransferSessions = coordinator.settings.transferSessions
        selection = []
        list.selection = []
        update()
    }

    private func observe() {
        track(for: self) {
            _ = (list.selection, list.contents, editor?.isSaved)
        } onChange: { model in
            Task { [weak model] in
                model?.update()
                model?.observe()
            }
        }
    }

    /// Brings the editor in line with the selection and the library.
    private func update() {
        if list.selection != selection {
            selection = list.selection
            new = nil
            test.cancel()
        } else if new != nil, selection.isEmpty, let editor, editor.isSaved {
            new = nil
            selection = [editor.draft.id]
            list.selection = selection
        }
        let wanted = new?.id ?? (selection.count == 1 ? selection.first : nil)
        if editor?.draft.id != wanted {
            retireEditor()
            editor = wanted.flatMap(editor(for:))
        }
        // The group, place and star can have been changed in the list.
        if let editor, let stored = list.connection(editor.draft.id) { editor.follow(stored) }
    }

    /// nil until the library has the connection.
    private func editor(for id: ConnectionID) -> ConnectionEditorModel? {
        if let editor = editors[id] { return editor }
        guard let library, let spec = new ?? list.connection(id) else { return nil }
        let editor = ConnectionEditorModel(spec, isSaved: new == nil, library: library, coordinator: coordinator)
        editor.onEdit = { [weak test] in test?.cancel() }
        editors[id] = editor
        return editor
    }

    /// Typed text is committed at once and saved behind the user's back.
    private func retireEditor() {
        guard let old = editor else { return }
        old.leave()
        let previous = finishing
        finishing = Task {
            await previous?.value
            await old.finish()
            // Of connections that were deleted or never saved.
            editors = editors.filter { id, _ in id == editor?.draft.id || list.connection(id) != nil }
        }
        editor = nil
    }

    /// The window closes: finishes the editor and cancels the test.
    public func close() async {
        test.cancel()
        await finishing?.value
        await editor?.finish()
    }

    // MARK: - Test and Connect

    /// Does nothing when the editor has values that cannot be tested.
    public func startTest() {
        guard let editor, editor.draft.protocol.canBeTested, editor.isComplete else { return }
        // What `finish` does at once. The test does not have to wait for the saving.
        editor.commitAll()
        test.start(editor.draft)
    }

    /// Connects in the frontmost main window. Selects the connection, whose editor shows a failure.
    public func connect(_ id: ConnectionID) async {
        guard connecting != id else { return }
        if list.selection != [id], list.connection(id) != nil { list.selection = [id] }
        connecting = id
        connectFailure = nil
        defer { if connecting == id { connecting = nil } }
        if let editor, editor.draft.id == id { await editor.finish() }
        // From the library, because the list hears of a change a little later.
        guard let library = await list.library.value,
            let spec = await library.contents.connections.first(where: { $0.id == id })
        else { return }
        let pin = await library.certificatePin(for: id)
        guard let window = window() else { return }
        let panes = window.paneVisits()
        do {
            if spec.protocol.isMountedBySystem {
                try await window.showShare(spec, in: .activePane, panes: panes)
            } else {
                try await coordinator.connect(
                    spec, isSaved: true, certificatePin: pin, origin: .window(window.model.id))
                try await window.show(spec, in: panes)
            }
        } catch {
            let error = error as? VFSError ?? .connectionLost
            if error != .cancelled { connectFailure = (id, error) }
        }
    }

    /// Why the last Connect failed, if it was one of this connection.
    public func connectFailure(of id: ConnectionID) -> VFSError? {
        connectFailure.flatMap { $0.connection == id ? $0.error : nil }
    }

    /// Leaves the failure of another connection.
    public func dismissConnectFailure(of id: ConnectionID) {
        if connectFailure?.connection == id { connectFailure = nil }
    }

    // MARK: - SSH configuration

    public func loadSSHAliases() async {
        sshAliases = await coordinator.sshConfigHosts() ?? []
    }

    public func readSSHHosts() async throws(ConnectionImportChoice.Failure) -> ConnectionImportChoice {
        try await ConnectionImportChoice.sshHosts(from: coordinator)
    }
}
