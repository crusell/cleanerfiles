import ConnectionStore
import Credentials
import Diagnostics
import EngineProtocol
import Foundation
import Observation
import VFS

/// The draft of one connection (ui.md section 7). A field is validated when it is committed, and a valid change is saved
/// at once. An edit never connects or disconnects anything.
///
/// The library and the Keychain are changed in the order of the user's actions: a password typed just before the host
/// changes is first stored for the old address, and then bound to the new one.
@MainActor @Observable
public final class ConnectionEditorModel {
    public enum SecretState: Equatable, Sendable {
        case none, stored
        case notSaved(CredentialError)
    }

    public private(set) var draft: ConnectionSpec
    public private(set) var isSaved: Bool
    /// The fields whose text, or whose stored value, is not valid.
    public private(set) var invalid: Set<ConnectionEditorField>
    /// The last change could not be written to the library.
    public private(set) var couldNotStore = false
    private var secretStates: [ConnectionEditorField: SecretState] = [:]

    @ObservationIgnored public weak var undoManager: UndoManager?
    /// After each change by the user, also of text that is not committed yet.
    @ObservationIgnored package var onEdit: (() -> Void)?

    /// Text that is not committed, or not valid.
    private var typed: [ConnectionEditorField: String] = [:]
    private var knownHosts: [KnownHost] = []
    @ObservationIgnored private var knownHostsLoads = 0
    /// The values that the library has from here. nil until the first save.
    @ObservationIgnored private var stored: ConnectionSpec?
    @ObservationIgnored private var lastWork: Task<Void, Never>?
    @ObservationIgnored private let library: ConnectionLibrary
    @ObservationIgnored private let coordinator: PromptCoordinator

    package init(
        _ connection: ConnectionSpec, isSaved: Bool, library: ConnectionLibrary, coordinator: PromptCoordinator
    ) {
        draft = connection
        self.isSaved = isSaved
        self.library = library
        self.coordinator = coordinator
        stored = isSaved ? connection : nil
        // The library does not validate what it loads. A new connection is merely not complete yet.
        invalid = isSaved ? Self.invalidFields(of: connection) : []
    }

    public var fields: [ConnectionEditorField] { ConnectionEditorField.fields(of: draft) }

    // MARK: - Text

    /// Empty for a secret, which is never shown, and for what is not text.
    public func text(of field: ConnectionEditorField) -> String { typed[field] ?? Self.text(of: field, in: draft) }

    /// Only keeps the text. It is validated by `commit`.
    public func type(_ text: String, in field: ConnectionEditorField) {
        guard !field.isReadOnly(in: draft) else { return }
        switch field.control {
        case .toggle, .popUp, .secret: return
        case .text, .integer, .file, .folder, .remotePath: break
        }
        guard text != self.text(of: field) else { return }
        typed[field] = text
        onEdit?()
    }

    public func commit(_ field: ConnectionEditorField) {
        guard let text = typed[field], fields.contains(field) else { return }
        var new = draft
        guard Self.put(text, in: field, of: &new), !Self.invalidFields(of: new).contains(field) else {
            invalid.insert(field)
            return
        }
        typed[field] = nil
        invalid.remove(field)
        if [.host, .url, .endpoint].contains(field), !isSaved, new.name.isEmpty { new.name = new.derivingHost.host }
        change(to: new)
    }

    private static func text(of field: ConnectionEditorField, in spec: ConnectionSpec) -> String {
        switch field {
        case .name: spec.name
        case .host: spec.host
        case .port: spec.port.map { String($0) } ?? ""
        case .user: spec.user ?? ""
        case .initialPath: spec.initialPath ?? ""
        case .localFolder: spec.localFolder ?? ""
        case .maxTransferSessions: String(spec.maxTransferSessions)
        case .privateKeyPath: spec.options.ssh?.privateKeyPath ?? ""
        case .agentSocketPath: spec.options.ssh?.agentSocketPath ?? ""
        case .jumpHost: spec.options.ssh?.jumpHost ?? ""
        case .serverTimeZone: spec.options.ftp?.serverTimeZone ?? ""
        case .url: spec.options.webdav?.url ?? ""
        case .endpoint: spec.options.s3?.effectiveEndpoint ?? ""
        case .region: spec.options.s3?.region ?? ""
        case .bucket: spec.options.s3?.bucket ?? ""
        case .share: if case .smb(let smb) = spec.options { smb.share } else { "" }
        case .protocol, .group, .authentication, .password, .passphrase, .reconnectAutomatically, .useUserConfig,
            .fallBackToSCP, .fsyncAfterUpload, .anonymous, .mode, .encoding, .listCommand, .keepAliveDuringTransfers,
            .provider, .httpAuthentication, .pathStyle, .sendACLHeaders, .useSessionToken, .profile:
            ""
        }
    }

    /// False when the text is not a number that the field can hold.
    private static func put(_ text: String, in field: ConnectionEditorField, of spec: inout ConnectionSpec) -> Bool {
        let optional = text.isEmpty ? nil : text
        switch field {
        case .name: spec.name = text
        case .host: spec.host = text
        case .port:
            spec.port = UInt16(text)
            return text.isEmpty || spec.port != nil
        case .user: spec.user = optional
        case .initialPath: spec.initialPath = optional
        case .localFolder: spec.localFolder = optional
        case .maxTransferSessions:
            guard let number = Int(text) else { return false }
            spec.maxTransferSessions = number
        case .privateKeyPath: spec.options.changeSSH { $0.privateKeyPath = optional }
        case .agentSocketPath: spec.options.changeSSH { $0.agentSocketPath = text }
        case .jumpHost: spec.options.changeSSH { $0.jumpHost = text }
        case .serverTimeZone: spec.options.changeFTP { $0.serverTimeZone = text }
        case .url: spec.options.changeWebDAV { $0.url = text }
        case .endpoint: spec.options.changeS3 { $0.endpoint = text }
        case .region: spec.options.changeS3 { $0.change(region: text) }
        case .bucket: spec.options.changeS3 { $0.bucket = text }
        case .share:
            if case .smb(var smb) = spec.options {
                smb.share = text
                spec.options = .smb(smb)
            }
        case .protocol, .group, .authentication, .password, .passphrase, .reconnectAutomatically, .useUserConfig,
            .fallBackToSCP, .fsyncAfterUpload, .anonymous, .mode, .encoding, .listCommand, .keepAliveDuringTransfers,
            .provider, .httpAuthentication, .pathStyle, .sendACLHeaders, .useSessionToken, .profile:
            break
        }
        return true
    }

    /// The draft is valid once the typed text is committed, and a login can begin, so that it can be tested and connected.
    public var isComplete: Bool {
        var new = draft
        for (field, text) in typed where fields.contains(field) {
            guard Self.put(text, in: field, of: &new) else { return false }
        }
        new = new.derivingHost
        // As `commit` does.
        if !isSaved, draft.name.isEmpty, new.name.isEmpty { new.name = new.host }
        return new.invalidFields().isEmpty && !new.lacksValue
    }

    private static func invalidFields(of spec: ConnectionSpec) -> Set<ConnectionEditorField> {
        Set(spec.invalidFields().compactMap { ConnectionEditorField(rawValue: $0.rawValue) })
    }

    // MARK: - Choices

    public func isOn(_ field: ConnectionEditorField) -> Bool {
        switch field {
        case .reconnectAutomatically: draft.reconnectAutomatically
        case .useUserConfig: draft.options.ssh?.useUserConfig ?? false
        case .fallBackToSCP: draft.options.sftp?.fallBackToSCP ?? false
        case .fsyncAfterUpload: draft.options.sftp?.fsyncAfterUpload ?? false
        case .anonymous: draft.options.ftp?.anonymous ?? false
        case .keepAliveDuringTransfers: draft.options.ftp?.keepAliveDuringTransfers ?? false
        case .pathStyle: draft.options.s3?.pathStyle ?? false
        case .sendACLHeaders: draft.options.s3?.sendACLHeaders ?? false
        case .useSessionToken: draft.options.s3?.useSessionToken ?? false
        default: false
        }
    }

    public func set(_ field: ConnectionEditorField, to isOn: Bool) {
        var new = draft
        switch field {
        case .reconnectAutomatically: new.reconnectAutomatically = isOn
        case .useUserConfig: new.options.changeSSH { $0.useUserConfig = isOn }
        case .fallBackToSCP: new.options.changeSFTP { $0.fallBackToSCP = isOn }
        case .fsyncAfterUpload: new.options.changeSFTP { $0.fsyncAfterUpload = isOn }
        case .anonymous: new.options.changeFTP { $0.anonymous = isOn }
        case .keepAliveDuringTransfers: new.options.changeFTP { $0.keepAliveDuringTransfers = isOn }
        case .pathStyle: new.options.changeS3 { $0.pathStyle = isOn }
        case .sendACLHeaders: new.options.changeS3 { $0.sendACLHeaders = isOn }
        case .useSessionToken: new.options.changeS3 { $0.useSessionToken = isOn }
        default: return
        }
        change(to: new)
    }

    /// Keeps every value whose option exists in both protocols.
    public func choose(_ protocol: ConnectionProtocol) {
        guard `protocol` != draft.protocol else { return }
        var new = draft
        new.protocol = `protocol`
        // The access key ID of S3 is no user name of another protocol.
        if `protocol` == .s3 || draft.protocol == .s3 { new.user = nil }
        switch (`protocol`, draft.options.ssh) {
        case (.sftp, let ssh?):
            var options = SFTPOptions()
            options.ssh = ssh
            new.options = .sftp(options)
        case (.scp, var ssh?):
            if !`protocol`.allows(ssh.authentication) { ssh.authentication = .agent }
            new.options = .scp(ssh)
        default:
            new.options = .defaults(for: `protocol`)
            // FTP and both FTPS have the same options.
            if let ftp = draft.options.ftp, new.options.ftp != nil { new.options = .ftp(ftp) }
        }
        change(to: new)
    }

    public func choose(_ authentication: SSHAuthentication) {
        guard draft.protocol.allows(authentication) else { return }
        var new = draft
        new.options.changeSSH { $0.authentication = authentication }
        change(to: new)
    }

    public func choose(group: UUID?) {
        let old = draft
        guard group != old.groupID else { return }
        draft.groupID = group
        onEdit?()
        registerUndo(from: old) { $0.choose(group: old.groupID) }
        save(replacing: old, groupOnly: true)
    }

    // MARK: - Saving

    func change(to values: ConnectionSpec) {
        let old = draft
        let new = values.abbreviatingHome(NSHomeDirectory()).derivingHost
        guard new != old else { return }
        draft = new

        // What the change itself made invalid, for example a user name that FTP accepts and SSH does not.
        invalid.formUnion(Self.invalidFields(of: new).subtracting(Self.invalidFields(of: old)))
        let fields = Set(fields)
        for field in ConnectionEditorField.allCases
        where !fields.contains(field) || Self.text(of: field, in: old) != Self.text(of: field, in: new) {
            typed[field] = nil
        }
        invalid = invalid.filter { typed[$0] != nil || Self.invalidFields(of: new).contains($0) }

        onEdit?()
        registerUndo(from: old) { $0.change(to: old.placed(as: $0.draft)) }
        save(replacing: old, groupOnly: false)
    }

    /// There is no step back to values that cannot be saved, such as those of a new connection without a host. The undo
    /// manager does not hold its target, so the handler holds the model.
    private func registerUndo(from old: ConnectionSpec, _ body: @escaping @MainActor (ConnectionEditorModel) -> Void) {
        guard old.invalidFields().isEmpty else { return }
        undoManager?.registerUndo(withTarget: self) { [self] _ in body(self) }
    }

    /// Does nothing for a new connection that is not complete yet.
    private func save(replacing old: ConnectionSpec, groupOnly: Bool) {
        let new = draft
        guard isSaved || new.invalidFields().isEmpty else { return }
        enqueue { model in
            let isFirst = !model.isSaved
            do {
                try await model.store(new, groupOnly: groupOnly)
                model.couldNotStore = false
            } catch {
                model.couldNotStore = true
                if groupOnly, let record = await model.record() { model.follow(record) }
            }
            for field in [ConnectionEditorField.password, .passphrase]
            where isFirst
                || Self.item(for: field, in: old)?.reference != Self.item(for: field, in: new)?.reference
            {
                // What could not be saved was for another key.
                if field == .passphrase { model.secretStates[field] = nil }
                await model.lookUp(field)
            }
        }
    }

    private func store(_ new: ConnectionSpec, groupOnly: Bool) async throws {
        guard isSaved else {
            try await library.save(new)
            isSaved = true
            stored = new
            return
        }
        if groupOnly {
            let group = new.groupID
            _ = try await library.edit(new.id) { @Sendable record in record.groupID = group }
            return
        }
        // nil means that it was deleted elsewhere, and it stays deleted.
        guard try await library.edit(new.id, { @Sendable record in record = new.placed(as: record) }) != nil else {
            return
        }
        if let old = stored?.accountReference, let address = new.accountReference, old != address {
            // The store logs a failure. The next connect then asks for the password.
            _ = try? await coordinator.credentials.rebind(old, to: address)
        }
        stored = new
    }

    private func record() async -> ConnectionSpec? {
        let id = draft.id
        return await library.contents.connections.first { $0.id == id }
    }

    /// Takes over only the group, place and star of the stored record. Not an edit.
    package func follow(_ stored: ConnectionSpec) {
        draft.groupID = stored.groupID
        draft.sortIndex = stored.sortIndex
        draft.isFavourite = stored.isFavourite
    }

    private func enqueue(_ work: @escaping @MainActor (ConnectionEditorModel) async -> Void) {
        let previous = lastWork
        lastWork = Task {
            await previous?.value
            await work(self)
        }
    }

    /// Commits every field with typed text.
    func commitAll() {
        for field in fields { commit(field) }
    }

    /// Commits every field with typed text and waits for the work in the chain.
    public func finish() async {
        commitAll()
        await lastWork?.value
    }

    /// The editor shows something else from now on. Commits the typed text, and takes the steps of this connection out of
    /// the undo manager of the window: undo must not change what is not shown.
    package func leave() {
        let undo = undoManager
        undoManager = nil
        commitAll()
        undo?.removeAllActions(withTarget: self)
    }

    // MARK: - Secrets

    public func secretState(of field: ConnectionEditorField) -> SecretState { secretStates[field] ?? .none }

    /// Only for a saved connection. Nothing in the editor keeps the secret once the Keychain has answered.
    public func replaceSecret(_ secret: Secret, for field: ConnectionEditorField) {
        guard isSaved, let (reference, name) = Self.item(for: field, in: draft) else { return }
        onEdit?()
        enqueue { model in
            // Otherwise the secret of a deleted connection would stay until the next launch.
            guard await model.record() != nil else { return }
            do throws(CredentialError) {
                try await model.coordinator.credentials.save(secret, for: reference, name: name)
                model.secretStates[field] = .stored
            } catch {
                model.secretStates[field] = .notSaved(error)
            }
        }
    }

    public func forgetSecret(of field: ConnectionEditorField) {
        let id = draft.id
        let keyPath = Self.keyPath(of: draft)
        guard field == .password || keyPath != nil else { return }
        onEdit?()
        enqueue { model in
            let credentials = model.coordinator.credentials
            if field == .password {
                try? await credentials.forgetPassword(forConnection: id)
            } else if let keyPath {
                try? await credentials.forgetPassphrase(path: keyPath)
            }
            model.secretStates[field] = nil
            // After a failure it is still there.
            await model.lookUp(field)
        }
    }

    /// Only asks whether there is a secret, and drops it at once.
    private func lookUp(_ field: ConnectionEditorField) async {
        guard isSaved, let (reference, _) = Self.item(for: field, in: draft) else {
            secretStates[field] = nil
            return
        }
        if case .found = try? await coordinator.credentials.secret(for: reference) {
            secretStates[field] = .stored
        } else if case .notSaved = secretStates[field] {
            // Still true, and the user has to see it.
        } else {
            secretStates[field] = nil
        }
    }

    /// The item that `PromptCoordinator` looks up when the engine asks for this secret, and its name. nil when none may be
    /// stored.
    private static func item(
        for field: ConnectionEditorField, in spec: ConnectionSpec
    ) -> (reference: CredentialReference, name: String)? {
        guard ConnectionEditorField.fields(of: spec).contains(field) else { return nil }
        let keyPath = field == .passphrase ? Self.keyPath(of: spec) : nil
        let reference =
            switch field {
            case .password: spec.passwordReference
            case .passphrase: keyPath.flatMap(spec.passphraseReference)
            default: CredentialReference?.none
            }
        return reference.map { ($0, spec.credentialName(keyPath: keyPath)) }
    }

    /// The path as ssh names it in its prompt, without `~`.
    private static func keyPath(of spec: ConnectionSpec) -> String? {
        guard let ssh = spec.options.ssh, ssh.authentication == .key, let path = ssh.privateKeyPath else { return nil }
        return path.hasPrefix("~/") ? NSHomeDirectory() + path.dropFirst() : path
    }

    // MARK: - Host keys

    /// The app's own entries for the address of the draft.
    public var hostKeys: [KnownHost] {
        guard draft.options.ssh != nil else { return [] }
        let pattern = KnownHost.pattern(host: draft.host.lowercased(), port: draft.port ?? SSHOptions.defaultPort)
        return knownHosts.filter { $0.hostPattern.lowercased() == pattern }
    }

    public func forget(_ key: KnownHost) {
        Task {
            _ = try? await coordinator.send(.forgetKnownHost(key))
            await loadKnownHosts()
        }
    }

    private func loadKnownHosts() async {
        knownHostsLoads += 1
        let load = knownHostsLoads
        let reply = try? await coordinator.send(.listKnownHosts)
        // A later load knows better.
        guard load == knownHostsLoads else { return }
        knownHosts = if case .knownHosts(let hosts) = reply { hosts } else { [] }
    }

    /// Looks up which secrets are stored and which host keys are trusted. Not an edit.
    public func refresh() async {
        enqueue { model in
            await model.lookUp(.password)
            await model.lookUp(.passphrase)
        }
        // Meanwhile, because the Keychain can take its time.
        await loadKnownHosts()
        await lastWork?.value
    }
}

extension ConnectionSpec {
    /// These values with what the editor does not own, as `other` has it: its group, place, star and sync switch.
    fileprivate func placed(as other: ConnectionSpec) -> ConnectionSpec {
        var copy = self
        copy.groupID = other.groupID
        copy.sortIndex = other.sortIndex
        copy.isFavourite = other.isFavourite
        copy.syncWithICloud = other.syncWithICloud
        return copy
    }
}

extension ConnectionOptions {
    fileprivate var sftp: SFTPOptions? { if case .sftp(let options) = self { options } else { nil } }

    fileprivate mutating func changeSFTP(_ body: (inout SFTPOptions) -> Void) {
        guard var options = sftp else { return }
        body(&options)
        self = .sftp(options)
    }

    fileprivate mutating func changeSSH(_ body: (inout SSHOptions) -> Void) {
        switch self {
        case .sftp: changeSFTP { body(&$0.ssh) }
        case .scp(var ssh):
            body(&ssh)
            self = .scp(ssh)
        case .smb, .ftp, .s3, .webdav: break
        }
    }
}
